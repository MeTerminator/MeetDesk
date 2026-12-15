import CryptoKit
import GameController
import SwiftUI
import WebKit

func unpack(_ data: Data, _ compressed: Bool) throws -> Data {
  let limit = 4 * 1024 * 1024
  guard data.count <= limit else { throw Failure("数据块过大") }
  if !compressed { return data }
  var buffer = Data(count: limit)
  let count = buffer.withUnsafeMutableBytes { dst in
    data.withUnsafeBytes { src in
      ZSTD_decompress(dst.baseAddress, limit, src.baseAddress, src.count)
    }
  }
  guard ZSTD_isError(count) == 0, count <= limit else { throw Failure("数据解压失败") }
  return buffer.prefix(count)
}

enum TerminalKeys {
  static let arrows = ["↑", "↓", "→", "←", "Ctrl+C", "Ctrl+V", "Ctrl+Z"]
  static let cursors = ["↑": "A", "↓": "B", "→": "C", "←": "D", "Home": "H", "End": "F"]
  static let extra =
    ["Home", "End", "Page Up", "Page Down", "Insert", "Delete"]
    + (1...12).map { "F\($0)" }
  static let controls = ["Ctrl+A", "Ctrl+D", "Ctrl+E", "Ctrl+L", "Ctrl+R", "Ctrl+U", "Ctrl+W"]
  static let sequences: [String: String] = {
    let suffixes = [
      "[5~", "[6~", "[2~", "[3~", "OP", "OQ", "OR", "OS",
      "[15~", "[17~", "[18~", "[19~", "[20~", "[21~", "[23~", "[24~",
    ]
    var result = Dictionary(
      uniqueKeysWithValues: zip(extra.dropFirst(2), suffixes.map { "\u{1b}" + $0 }))
    result["Esc"] = "\u{1b}"
    result["Tab"] = "\t"
    for key in controls + ["Ctrl+C", "Ctrl+Z"] {
      if let ascii = key.utf8.last { result[key] = String(UnicodeScalar(ascii - 64)) }
    }
    return result
  }()
}

@MainActor @Observable final class Terminal: NSObject, WKScriptMessageHandler {
  weak var owner: Session?
  var selected: Int32 = 1
  var ids: [Int32] = [1]
  private var nextID: Int32 = 2
  var canCreate: Bool {
    // The first open reports existing processes and reserves their IDs.
    !frozen && !pendingReconnect && ids.count < 8 && (ids.isEmpty || !active.isEmpty)
  }
  func create() {
    guard canCreate else { return }
    if nextID == .max { nextID = 1 }
    while ids.contains(nextID) { nextID += 1 }
    ids.append(nextID)
    show(nextID)
  }
  func key(_ name: String) {
    if let suffix = TerminalKeys.cursors[name] {
      cursor(suffix)
    } else if let text = TerminalKeys.sequences[name] {
      input(text)
    }
  }
  var cols: UInt32 = 80
  var rows: UInt32 = 24
  var status = "正在打开终端"
  var notice = ""
  private struct Grid: Equatable {
    let cols: UInt32
    let rows: UInt32
  }
  @ObservationIgnored private var sentGrid = [Int32: Grid]()
  private(set) var openError: String?
  static let fontSizes = [12, 14, 16, 18, 20, 24]
  var font = UserDefaults.standard.object(forKey: "terminal.fontSize") as? Int ?? 14 {
    didSet { UserDefaults.standard.set(font, forKey: "terminal.fontSize") }
  }
  weak var web: WKWebView?
  var pendingReconnect = false
  private var shouldFocusKeyboard: Bool {
    GCKeyboard.coalesced != nil && (web as? ConsoleWebView)?.softwareKeyboardVisible == false
  }
  func activateReconnect() {
    guard pendingReconnect, !frozen, openError == nil, active.contains(selected) else { return }
    pendingReconnect = false
    rememberSelection()
    script("activateReconnect(\(shouldFocusKeyboard))")
  }
  private func rememberSelection() {
    // A failed retry or browsing the transcript must not change the next reconnect.
    guard !pendingReconnect, !frozen else { return }
    if resumable && selected > 0 {
      UserDefaults.standard.set(Int(selected), forKey: selectedKey)
    } else {
      UserDefaults.standard.removeObject(forKey: selectedKey)
    }
  }
  var titles: [Int32: String] = [:]
  var active = Set<Int32>()
  private(set) var frozen = false
  private(set) var resumable = false
  private var pids: [Int32: UInt32] = [:]
  private var states: [Int32: String] = [:]
  private var opening = Set<Int32>()
  private var replay = Set<Int32>()
  func state(_ id: Int32) -> String {
    let label = frozen ? "只读记录" : states[id] ?? "正在连接"
    guard let pid = pids[id], pid > 0 else { return label }
    return label + " · PID \(pid)"
  }
  func sessionLabel(_ id: Int32) -> String {
    title(id) + (id == selected ? " · 当前" : "") + "\n" + state(id)
  }
  func cursor(_ suffix: String) {
    guard !frozen, active.contains(selected), ["A", "B", "C", "D", "H", "F"].contains(suffix) else {
      return
    }
    script("cursorKey(\(selected),'\(suffix)')")
  }
  private func remove(_ id: Int32) {
    guard ids.contains(id) else { return }
    opening.remove(id)
    replay.remove(id)
    states[id] = nil
    sentGrid[id] = nil
    active.remove(id)
    if pids.removeValue(forKey: id) != nil {
      UserDefaults.standard.removeObject(forKey: selectedKey + ".name.\(id)")
      UserDefaults.standard.removeObject(forKey: selectedKey + ".pid.\(id)")
    }
    titles[id] = nil
    ids.removeAll { $0 == id }
    script("dispose(\(id))")
    if selected == id {
      if !pendingReconnect, let first = ids.first {
        select(first)
      } else {
        selected = 0
        rememberSelection()
      }
    }
  }
  private func finished(_ id: Int32, reason: String) {
    let current = selected == id
    remove(id)
    // A reconnect replaces the read-only transcript only when its original
    // process is ready. A different restored tab must not complete the swap.
    if current && pendingReconnect { openError = reason }
    if selected == 0 {
      status = reason
      notice = ""
    } else {
      notice = reason
    }
  }
  var selectedKey: String {
    guard let owner else { return "terminal.detached" }
    return "terminal."
      + Files.digest(
        [
          owner.account.base.absoluteString,
          owner.account.welcome?.deviceId ?? "", owner.device.id,
        ].joined(separator: "|"))
  }
  func freeze() {
    frozen = true
    web?.endEditing(true)
    script("freezeSessions()")
  }
  func accepts(_ id: Int32) -> Bool {
    !pendingReconnect && !frozen && selected == id && active.contains(id)
  }
  func canClose(_ id: Int32) -> Bool {
    !pendingReconnect && !frozen && selected == id && (active.contains(id) || opening.contains(id))
  }
  func endProcess(_ id: Int32) {
    guard canClose(id) else { return }
    action(.with { $0.close.terminalID = id })
  }
  func rename(_ name: String, in id: Int32) {
    guard accepts(id) else { return }
    let value = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
    guard !value.isEmpty else { return }
    titles[selected] = value
    if resumable, let pid = pids[selected], pid != 0 {
      UserDefaults.standard.set(titles[selected], forKey: selectedKey + ".name.\(selected)")
      UserDefaults.standard.set(Int(pid), forKey: selectedKey + ".pid.\(selected)")
    }
  }
  func title(_ id: Int32) -> String { titles[id] ?? "会话 \(id)" }
  func start(_ session: Session) {
    owner = session
    if let id = Int32(exactly: UserDefaults.standard.integer(forKey: selectedKey)), id > 0,
      id < Int32.max
    {
      selected = id
      nextID = id + 1
      ids = [id]
    }
  }
  func find(_ text: String, _ direction: Int) {
    guard !text.isEmpty else { return }
    web?.callAsyncJavaScript(
      "searchBuffer(query,direction)", arguments: ["query": text, "direction": direction], in: nil,
      in: .page, completionHandler: nil)
  }
  func script(_ js: String) { web?.evaluateJavaScript(js) }
  func canSend(_ action: Hbb_TerminalAction) -> Bool {
    guard !frozen, !pendingReconnect || openError == nil else { return false }
    // Selection can change while a valid command waits for the writer.
    switch action.union {
    case .open(let o): return opening.contains(o.terminalID)
    case .data(let d): return active.contains(d.terminalID)
    case .resize(let r): return ids.contains(r.terminalID)
    case .close(let c): return ids.contains(c.terminalID)
    case nil: return false
    }
  }
  func action(_ a: Hbb_TerminalAction) {
    guard !frozen else { return }
    // WebKit reports the grid from layout, page load and tab focus. Each
    // process retains its own last dimensions while another tab is visible.
    switch a.union {
    case .open(let o): sentGrid[o.terminalID] = Grid(cols: o.cols, rows: o.rows)
    case .resize(let r):
      let grid = Grid(cols: r.cols, rows: r.rows)
      guard sentGrid[r.terminalID] != grid else { return }
      sentGrid[r.terminalID] = grid
    default: break
    }
    owner?.post(.with { $0.terminalAction = a })
  }
  func select(_ id: Int32) {
    guard !pendingReconnect, ids.contains(id), frozen || active.contains(id) || opening.contains(id) else { return }
    show(id)
  }
  private func show(_ id: Int32) {
    let hardwareKeyboard = shouldFocusKeyboard
    if selected != id && !hardwareKeyboard { web?.endEditing(true) }
    selected = id
    nextID = max(nextID, id + 1)
    openError = nil
    script("show(\(id),\(hardwareKeyboard))")
    if frozen { return }
    status = state(id)
    if resumable { rememberSelection() }
    if active.contains(id) { return }
    guard opening.insert(id).inserted else { return }
    action(
      .with {
        $0.open.terminalID = id
        $0.open.cols = cols
        $0.open.rows = rows
      })
  }
  @discardableResult func paste(_ text: String, enter: Bool, to id: Int32) -> Bool {
    guard accepts(id), text.utf16.count <= 1_048_576, let web else { return false }
    web.callAsyncJavaScript(
      "pasteText(id,text,enter)",
      arguments: ["id": id, "text": text, "enter": enter], in: nil, in: .page,
      completionHandler: nil)
    return true
  }
  func input(_ text: String) { sendData(text, to: selected) }
  private func sendData(_ text: String, to id: Int32) {
    guard !pendingReconnect, !frozen, active.contains(id) else { return }
    action(
      .with {
        $0.data.terminalID = id
        $0.data.data = Data(text.utf8)
      })
  }
  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard !frozen, message.webView === web, message.frameInfo.isMainFrame,
      let body = message.body as? [String: Any]
    else {
      return
    }
    if let report = body["report"] as? String, let id = body["id"] as? Int32 {
      sendData(report, to: id)
      return
    }
    if let text = body["input"] as? String, body["id"] as? Int32 == selected { input(text) }
    if let c = body["cols"] as? UInt32, let r = body["rows"] as? UInt32,
      let id = body["id"] as? Int32
    {
      resize(id, columns: c, lines: r, initial: body["ready"] as? Bool == true)
    }
  }
  func resize(_ id: Int32, columns: UInt32, lines: UInt32, initial: Bool) {
    guard !frozen, selected > 0, initial || id == selected else { return }
    cols = max(10, min(columns, 500))
    rows = max(2, min(lines, 300))
    if initial {
      script("size(\(font))")
      show(selected)
    } else if active.contains(id) || opening.contains(id) {
      action(
        .with {
          $0.resize.terminalID = id
          $0.resize.cols = cols
          $0.resize.rows = rows
        })
    }
  }
  func handle(_ r: Hbb_TerminalResponse) throws {
    guard !frozen, !pendingReconnect || openError == nil else { return }
    switch r.union {
    case .opened(let o):
      guard ids.contains(o.terminalID) else { return }
      opening.remove(o.terminalID)
      guard o.success else {
        let reason = o.message.isEmpty ? "主机未能打开终端" : o.message
        finished(o.terminalID, reason: ids.count > 1 ? title(o.terminalID) + " · " + reason : reason)
        return
      }
      if selected == o.terminalID { openError = nil }
      active.insert(o.terminalID)
      resumable = o.serviceID.hasPrefix("mdterm1-")
      let id = o.terminalID
      let defaults = UserDefaults.standard
      let nameKey = selectedKey + ".name.\(id)"
      let pidKey = selectedKey + ".pid.\(id)"
      pids[id] = o.pid
      if o.replayTerminalOutput { replay.insert(id) } else { replay.remove(id) }
      if o.replayTerminalOutput || o.message.hasPrefix("Reconnected to existing terminal") {
        states[id] = "已接回原进程"
      } else if o.message.hasPrefix("Terminal opened") {
        states[id] = "新建进程"
      } else {
        states[id] = "已连接"
      }
      if resumable && o.pid != 0 && defaults.integer(forKey: pidKey) == Int(o.pid) {
        titles[id] = defaults.string(forKey: nameKey)
      } else {
        defaults.removeObject(forKey: nameKey)
        defaults.removeObject(forKey: pidKey)
        titles[id] = nil
      }
      if selected == id { rememberSelection() }
      if selected == id { status = state(id) }
      for id in o.persistentSessions where id > 0 && id < Int32.max && !ids.contains(id) {
        guard ids.count < 8 else { break }
        ids.append(id)
        nextID = max(nextID, id + 1)
        opening.insert(id)
        // A background shell can replay output before it is selected.
        script("get(\(id),\(cols),\(rows));void 0")
        action(
          .with {
            $0.open.terminalID = id
            $0.open.cols = cols
            $0.open.rows = rows
          })
      }
    case .data(let d):
      guard ids.contains(d.terminalID) else { return }
      let base64 = try unpack(d.data, d.compressed).base64EncodedString()
      let replaying = replay.remove(d.terminalID) != nil
      script("out(\(d.terminalID),'\(base64)',\(replaying))")
    case .closed(let c):
      guard ids.contains(c.terminalID) else { return }
      finished(c.terminalID, reason: "\(title(c.terminalID)) 已退出 · \(c.exitCode)")
    case .error(let e):
      guard e.terminalID == 0 || ids.contains(e.terminalID) else { return }
      if e.terminalID != 0 && e.terminalID != selected {
        notice = title(e.terminalID) + " · " + e.message
      } else {
        status = e.message
        if active.isEmpty { openError = status }
      }
    default: break
    }
  }
}
// WebKit can coalesce or delay its window resize during a SwiftUI layout change.
// Send the final native viewport even if it changed while xterm was loading.
private final class ConsoleWebView: WKWebView, WKNavigationDelegate {
  private var reported = CGSize.zero
  private(set) var softwareKeyboardVisible = false
  override func didMoveToWindow() {
    super.didMoveToWindow()
    let center = NotificationCenter.default
    for event in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidHideNotification] {
      center.removeObserver(self, name: event, object: nil)
      if window != nil {
        center.addObserver(self, selector: #selector(keyboardChanged), name: event, object: nil)
      }
    }
  }
  @objc private func keyboardChanged(_ note: Notification) {
    // Physical and software keyboards may coexist. Keep the software keyboard
    // with the process the user tapped, even while the menu changes focus.
    guard note.name != UIResponder.keyboardDidHideNotification, let window,
      let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
      let screen = window.windowScene?.screen
    else {
      softwareKeyboardVisible = false
      return
    }
    let local = window.convert(frame, from: screen.coordinateSpace)
    softwareKeyboardVisible = window.bounds.intersection(local).height > 100
  }
  override func layoutSubviews() {
    super.layoutSubviews()
    reportViewport()
  }
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    reported = .zero
    reportViewport()
  }
  private func reportViewport() {
    let size = bounds.size
    guard !isLoading, size.width > 0, size.height > 0, size != reported else { return }
    reported = size
    evaluateJavaScript("window.nativeViewport?.(\(size.width),\(size.height))")
  }
}

struct Console: UIViewRepresentable {
  let terminal: Terminal
  func makeUIView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.userContentController.add(terminal, name: "bridge")
    config.userContentController.addUserScript(WKUserScript(
      source: "window.initialTerminal = {id:\(terminal.selected), font:\(terminal.font), pending:\(terminal.pendingReconnect)}",
      injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let web = ConsoleWebView(frame: .zero, configuration: config)
    web.navigationDelegate = web
    web.scrollView.isScrollEnabled = false
    web.isOpaque = false
    web.backgroundColor = UIColor(Color(hex: 0x13202b))
    terminal.web = web
    if let file = Bundle.main.url(
      forResource: "console", withExtension: "html", subdirectory: "terminal")
    {
      web.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
    }
    return web
  }
  func updateUIView(_ view: WKWebView, context: Context) {
    terminal.script("size(\(terminal.font))")
  }
  static func dismantleUIView(_ web: WKWebView, coordinator: ()) {
    web.configuration.userContentController.removeScriptMessageHandler(forName: "bridge")
  }
}

// Swift String equality merges canonically equivalent sequences. Remote filesystems
// can store both, so row IDs and selections must use the spelling sent on the wire.
struct RemoteFileID: Hashable, ExpressibleByStringLiteral, Sendable {
  private let bytes: Data
  init(_ value: String) { bytes = Data(value.utf8) }
  init(stringLiteral value: String) { self.init(value) }
}

extension Hbb_FileEntry {
  var fileID: RemoteFileID { RemoteFileID(name) }
  var isDirectory: Bool { entryType.rawValue < 4 }
  var canManage: Bool { entryType != .dirDrive }
  func metadata(path: String) -> String {
    let type: String
    switch entryType {
    case .dir: type = "文件夹"
    case .dirLink: type = "文件夹链接"
    case .fileLink: type = "文件链接"
    case .dirDrive: type = "磁盘"
    default: type = "文件"
    }
    var lines = ["电脑路径 · " + path, "类型 · " + type]
    if isHidden { lines.append("属性 · 隐藏") }
    if !isDirectory { lines.append("大小 · \(size.formatted()) 字节") }
    if modifiedTime > 0 && modifiedTime <= UInt64(Int64.max / 1000) {
      let date = Date(timeIntervalSince1970: Double(modifiedTime))
      lines.append("修改时间 · " + date.formatted(date: .abbreviated, time: .standard))
    }
    return lines.joined(separator: "\n")
  }

  var renameSelection: NSRange {
    let end: String.Index
    if !isDirectory, let dot = name.lastIndex(of: "."), dot != name.startIndex,
      name.index(after: dot) != name.endIndex {
      end = dot
    } else {
      end = name.endIndex
    }
    return NSRange(name.startIndex..<end, in: name)
  }

  func browsePath(in parent: String, separator: String) -> String {
    if entryType == .dirDrive { return name.hasSuffix(separator) ? name : name + separator }
    let base = separator == "\\" ? parent.replacingOccurrences(of: "/", with: "\\") : parent
    return base + (base.hasSuffix(separator) ? "" : separator) + name
  }
}

enum FileOrder: Int, CaseIterable {
  case ascending, descending, recent, largest
  static let key = "file-browser.sort-order"
  var label: String {
    switch self {
    case .ascending: return "名称 A–Z"
    case .descending: return "名称 Z–A"
    case .recent: return "最近修改"
    case .largest: return "文件从大到小"
    }
  }

  func sorted(_ entries: [Hbb_FileEntry]) -> [Hbb_FileEntry] {
    entries.sorted { a, b in
      if a.isDirectory != b.isDirectory { return a.isDirectory }
      if self == .recent && a.modifiedTime != b.modifiedTime {
        return a.modifiedTime > b.modifiedTime
      }
      if self == .largest && a.size != b.size { return a.size > b.size }
      let order = a.name.compare(b.name, options: [.caseInsensitive, .literal])
      return self == .descending ? order == .orderedDescending : order == .orderedAscending
    }
  }
}

struct DownloadSelection {
  static func eligible(_ entry: Hbb_FileEntry) -> Bool {
    !entry.isDirectory && Files.nameError(entry.name, windows: false) == nil
  }
  let visible: [Hbb_FileEntry]
  let checked: [Hbb_FileEntry]
  let bytes: UInt64
  private let selected: Set<RemoteFileID>
  private let filtered: Bool
  private var allVisible: Bool {
    !visible.isEmpty && visible.allSatisfy { selected.contains($0.fileID) }
  }
  init(entries: [Hbb_FileEntry], selected: Set<RemoteFileID>, query: String, selectedOnly: Bool) {
    let term = RemoteSearch(query)
    filtered = !term.lower.isEmpty
    let candidates = entries.filter(Self.eligible)
    checked = candidates.filter { selected.contains($0.fileID) }
    self.selected = Set(checked.map(\.fileID))
    visible =
      selectedOnly
      ? checked
      : candidates.filter { term.matches($0.name) }
    bytes = checked.reduce(0) { total, entry in
      let (next, overflow) = total.addingReportingOverflow(entry.size)
      return overflow ? UInt64.max : next
    }
  }
  var actionTitle: String {
    if filtered { return allVisible ? "取消选中匹配项" : "全选匹配项" }
    return allVisible ? "取消全选" : "全选"
  }
  func toggleVisible() -> Set<RemoteFileID> {
    let names = visible.map(\.fileID)
    return allVisible ? selected.subtracting(names) : selected.union(names)
  }
}

struct DownloadTarget: Sendable {
  let folder: URL
  var rename: String? = nil

  struct Output {
    let url: URL
    let bookmark: Data?
  }

  func save(_ source: URL, original: String) throws -> Output {
    let name = rename ?? original
    guard !["", ".", ".."].contains(name), !name.contains("/"), !name.contains("\\"),
      !name.contains("\0")
    else { throw Failure("文件名无效") }
    let scoped = folder.startAccessingSecurityScopedResource()
    defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
    var coordination: NSError?
    var result: Result<Output, Error>?
    NSFileCoordinator().coordinate(writingItemAt: folder, options: [], error: &coordination) {
      directory in
      result = Result {
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        let manager = FileManager.default
        // An exclusive copy also handles a name taken after the directory was listed.
        for index in 0...9999 {
          try Task.checkCancellation()
          let candidate = index == 0 ? name : "\(base) (\(index))\(suffix)"
          let url = directory.appending(component: candidate, directoryHint: .notDirectory)
          do {
            try manager.copyItem(at: source, to: url)
          } catch CocoaError.fileWriteFileExists { continue }
          return Output(url: url, bookmark: try? url.bookmarkData(options: .minimalBookmark))
        }
        throw Failure("目录中同名文件过多")
      }
    }
    if let result { return try result.get() }
    if let coordination { throw coordination }
    throw Failure("无法写入所选目录")
  }
}

// The host identifies a staged upload by size and whole seconds. Keep its timestamp
// for a re-export of the same bytes, but distinguish edits made within one second.
struct UploadVersion {
  let modified: UInt64
  let matching: Bool
  let value: String

  init(hash: String, previous: String?, now: UInt64, original: UInt64) {
    var stamp = now
    var same = false
    if let previous, let split = previous.lastIndex(of: ":"),
      let time = UInt64(previous[previous.index(after: split)...]),
      time > now - min(now, 172800), time < now + 86400
    {
      same = previous[..<split] == hash
      stamp = same ? time : max(now, time + 1)
    } else if previous == hash, original > 0 {
      // Earlier iOS releases stored only the hash and sent the source timestamp.
      same = true
      stamp = original
    }
    modified = stamp
    matching = same
    value = hash + ":" + String(stamp)
  }
}

// Active file sessions for one host share the same observable list. Weak values
// let the last closed session release the records and their security bookmarks.
@MainActor @Observable final class TransferHistory {
  private static let active = NSMapTable<NSString, TransferHistory>.strongToWeakObjects()
  private let key: String?
  private(set) var records: [TransferRecord]

  init(records: [TransferRecord] = [], key: String? = nil) {
    self.records = records
    self.key = key
  }

  static func shared(scope: String) -> TransferHistory {
    let key = "history." + scope
    if let current = active.object(forKey: key as NSString) { return current }
    let records = UserDefaults.standard.data(forKey: key).flatMap {
      try? JSONDecoder().decode([TransferRecord].self, from: $0)
    } ?? []
    let history = TransferHistory(records: records, key: key)
    active.setObject(history, forKey: key as NSString)
    return history
  }

  func prepend(_ record: TransferRecord) {
    records = [record] + records.prefix(99)
    if let key, let data = try? JSONEncoder().encode(records) {
      UserDefaults.standard.set(data, forKey: key)
    }
  }
}

@MainActor @Observable final class DownloadReviewState {
  var query = ""
  var selectedOnly = false
  @ObservationIgnored var top: RemoteFileID?
  @ObservationIgnored var checkedTop: RemoteFileID?

  func snapshot() -> DownloadReviewState {
    let copy = DownloadReviewState()
    copy.query = query
    copy.selectedOnly = selectedOnly
    copy.top = top
    copy.checkedTop = checkedTop
    return copy
  }
}

@MainActor @Observable final class Files {
  weak var owner: Session?
  var initial = ""
  var directory = Hbb_FileDirectory()
  var browser = DirectoryNavigation()
  var pendingEdit: DirectoryNavigation.Edit?
  var hidden: Bool {
    get { browser.current.hidden }
    set { browser.current.hidden = newValue }
  }
  var notice = ""
  var busy = false
  private(set) var paused = false
  // Preparation, metadata writes and block sending run consecutively for the same job.
  @ObservationIgnored private var announcedJob: Int32?
  @ObservationIgnored private var uploadWaiter: CheckedContinuation<Void, Never>?

  private func waitForUpload(_ id: Int32) async throws {
    while paused && busy && job == id {
      try Task.checkCancellation()
      await withCheckedContinuation { uploadWaiter = $0 }
    }
    try Task.checkCancellation()
    guard busy, job == id else { throw CancellationError() }
  }

  // Run on the serialized writer, after any preceding packet. A cancelled
  // request that never left this device must not start a job on the host.
  func prepareWrite(_ message: Hbb_Message) async -> Bool {
    let id: Int32
    let startsJob: Bool
    switch message.union {
    case .fileAction(let action):
      switch action.union {
      case .send(let request): id = request.id; startsJob = true
      case .receive(let request): id = request.id; startsJob = true
      case .sendConfirm(let confirm): id = confirm.id; startsJob = false
      case .cancel(let cancel):
        guard announcedJob == cancel.id else { return false }
        announcedJob = nil
        return true
      default: return true
      }
    case .fileResponse(let response):
      guard case .digest(let digest) = response.union else { return true }
      id = digest.id
      startsJob = false
    default: return true
    }
    guard busy, id == job else { return false }
    if upload && paused {
      do { try await waitForUpload(id) } catch { return false }
    }
    if startsJob { announcedJob = id }
    return announcedJob == id
  }

  private func wakeUpload() {
    let waiter = uploadWaiter
    uploadWaiter = nil
    waiter?.resume()
  }

  var transferState: String {
    if saving { return "正在保存" }
    if paused { return "已暂停" }
    if preparing != nil { return "正在准备" }
    return upload ? "正在发送" : "正在接收"
  }
  var transferRatio: Double? {
    guard size > 0, preparing == nil else { return nil }
    return min(1, Double(progress) / Double(size))
  }
  var transferPercent: Int? { transferRatio.map { Int((100 * $0).rounded()) } }
  var activeDownload: Hbb_FileEntry?
  var activeUpload: URL?
  struct MediaSelection: Identifiable {
    let id = UUID()
    var name: String
    let load: @MainActor () async throws -> PickedMedia
  }
  private(set) var mediaQueue = [MediaSelection]()
  private var readingMedia: Task<Void, Never>?
  private var activeMedia: (source: MediaSelection, file: PickedMedia)?
  var loadingMedia: Bool { readingMedia != nil }
  private var noUploads: Bool { uploads.isEmpty && mediaQueue.isEmpty }

  func enqueueMedia(_ items: [MediaSelection], to path: String) {
    guard !occupied, pendingCount == 0, !items.isEmpty, !path.isEmpty,
      !(separator == "\\" && path == "/") else { return }
    uploadFolder = path
    mediaQueue = items
    next()
  }

  // Keep the item queued until its provider finishes. Interruptions can then
  // retry from the original picker item without keeping a whole batch on disk.
  private func readMedia(_ item: MediaSelection) {
    readingMedia = Task { [weak self] in
      do {
        let file = try await item.load()
        guard !Task.isCancelled, let self else { return }
        readingMedia = nil
        var source = mediaQueue.removeFirst()
        source.name = file.url.lastPathComponent
        activeMedia = (source, file)
        send(file.url)
      } catch {
        guard !Task.isCancelled, let self else { return }
        readingMedia = nil
        mediaQueue.removeFirst()
        failed(error.localizedDescription, source: .media(item))
      }
    }
  }

  private func stopReadingMedia() {
    readingMedia?.cancel()
    readingMedia = nil
  }

  enum Source {
    case media(MediaSelection)
    case upload(URL)
    case download(Hbb_FileEntry)
    var name: String {
      switch self {
      case .media(let item): item.name
      case .upload(let url): url.lastPathComponent
      case .download(let entry): entry.name
      }
    }
    var retryTitle: String {
      switch self {
      case .media, .upload: "重试发送"
      case .download: "重试下载"
      }
    }
  }
  struct FailedItem: Identifiable {
    let id = UUID()
    let source: Source
    let path: String
    let reason: String
    let batch: DownloadBatch?
    let destination: DownloadTarget?
  }
  private var destination: DownloadTarget?
  private var exporting: Task<Void, Never>?
  var saving: Bool { exporting != nil }

  // Keep a fully received file alive across picker cancellations, provider errors
  // and disconnects. A background copy can outlive the session that started it.
  private final class PendingSave: Sendable {
    let source: URL
    init(_ source: URL) { self.source = source }
    deinit { try? FileManager.default.removeItem(at: source) }
  }
  private var pendingSave: PendingSave?
  var needsSaveLocation: Bool { pendingSave != nil }
  var saveName: String { destination?.rename ?? filename }

  nonisolated static func pickerError(_ error: Error, folder: Bool) -> String? {
    switch error {
    case CocoaError.userCancelled, URLError.cancelled, is CancellationError: return nil
    case CocoaError.fileReadNoPermission: return folder ? "目录访问权限已失效" : "文件读取权限已失效"
    case CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile:
      return folder ? "目录不存在，请重新选择" : "无法读取文件，请检查文件是否已移动或删除"
    default: return (folder ? "无法选择目录" : "无法选择文件") + " · " + error.localizedDescription
    }
  }

  func finishSavePicker(_ result: Result<URL, Error>, job expected: Int32) {
    guard needsSaveLocation, job == expected, !saving else { return }
    switch result {
    case .success(let folder): savePending(in: folder, job: expected)
    case .failure(let error):
      if let message = Self.pickerError(error, folder: true) { notice = message }
    }
  }

  func savePending(in folder: URL, job expected: Int32) {
    guard let pendingSave, job == expected, !saving else { return }
    export(pendingSave.source, to: DownloadTarget(folder: folder, rename: destination?.rename))
  }

  func discardPending(job expected: Int32) {
    guard needsSaveLocation, job == expected, !saving else { return }
    cancel()
    notice = "已取消保存"
  }

  // All failed entries in a batch share the directory and review they came
  // from. Later browsing or starting another batch must not replace either.
  final class DownloadBatch {
    let browser: DirectoryNavigation
    let review: DownloadReviewState?

    @MainActor init(_ files: Files) {
      var browser = files.browser
      browser.pending = nil
      let visit = browser.current
      browser.current = .init(path: files.directory.path, query: visit.query,
        filterOpen: visit.filterOpen, hidden: visit.hidden, order: visit.order)
      let position = browser.current.position
      position.top = visit.position.top
      position.index = visit.position.index
      position.clipped = visit.position.clipped
      position.height = visit.position.height
      self.browser = browser
      review = files.activeReview?.snapshot()
    }
  }
  private var batch: DownloadBatch?
  private var retryBatch: DownloadBatch?
  private var queuedBatch: DownloadBatch?
  private var singleDownload = false
  private var failureCount: String { failures.isEmpty ? "" : " · 失败 " + String(failures.count) }
  private var transferStatus: String {
    if saving { return "正在保存" }
    if needsSaveLocation { return "等待保存" }
    return "传输中 · " + String(pendingCount)
  }
  var queueTitle: String { transferStatus + failureCount }
  var batchSummary: String { "本批已保存 \(batchSaved) / \(batchTotal) 项" }
  var directoryTransferTitle: String? {
    let status: String
    if singleDownload {
      if pendingCount > 0 {
        status = paused ? "已暂停" : transferStatus
      } else {
        status = "本次已接收 \(receivedCount) 项" + failureCount
      }
    } else if batchTotal > 0 {
      status = batchSummary
    } else {
      return nil
    }
    return status + " · 查看传输"
  }
  var batchTotal = 0
  var batchSaved = 0
  func enqueueDownloads(_ entries: [Hbb_FileEntry], to target: DownloadTarget? = nil) {
    guard !occupied, pendingCount == 0, !entries.isEmpty else { return }
    batch = DownloadBatch(self)
    activeReview = nil
    destination = target
    queuedBatch = batch
    singleDownload = false
    batchTotal = entries.count
    batchSaved = 0
    downloads = entries
    next()
  }
  var failures = [FailedItem]()
  var sentCount = 0
  var receivedCount = 0
  private var retryPath: String?
  var transferPath: String {
    retryPath ?? uploadFolder ?? queuedBatch?.browser.current.path ?? directory.path
  }
  func retryFailed(_ item: FailedItem) {
    guard !occupied, pendingCount == 0,
      let index = failures.firstIndex(where: { $0.id == item.id })
    else { return }
    failures.remove(at: index)
    retryPath = item.path
    retryBatch = item.batch
    destination = item.destination
    switch item.source {
    case .download(let entry): download(entry)
    case .upload(let url): send(url)
    case .media(let selection):
      uploadFolder = item.path
      mediaQueue = [selection]
      next()
    }
  }
  private func failed(_ message: String, source: Source? = nil, cancelRemote: Bool = false) {
    let reason = message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未知错误" : message
    let current = activeMedia.map { Source.media($0.source) } ?? source
      ?? activeUpload.map(Source.upload) ?? activeDownload.map(Source.download)
    if let current {
      failures.append(
        FailedItem(
          source: current, path: transferPath, reason: reason, batch: retryBatch,
          destination: destination))
    }
    notice = current.map { "传输失败 · " + $0.name + " · " + reason } ?? reason
    if cancelRemote && busy { action(.with { $0.cancel.id = job }) }
    stop()
    retryBatch = nil
    retryPath = nil
    if downloads.isEmpty { destination = nil }
    if noUploads { uploadFolder = nil }
    if pendingCount > 0 {
      // Do not recurse through a batch of invalid filenames.
      Task { [weak self] in self?.next() }
    }
  }
  struct HistoryVisit {
    let record: TransferRecord
    var targetPath: String
    let position: HistoryPosition
    let browsing: Bool
    let directory: Hbb_FileDirectory
    let browser: DirectoryNavigation
    let selected: Set<RemoteFileID>
    let highlighted: String?
  }
  var historyVisit: HistoryVisit?
  private var restoreVisit: HistoryVisit?
  private var pendingHighlight: String?
  var reveal: TransferRecord?
  var highlighted: String? {
    didSet {
      if let oldValue, highlighted?.utf8.elementsEqual(oldValue.utf8) != true, notice == "已定位 · " + oldValue { notice = "" }
    }
  }
  var canLocate: Bool { !occupied && pendingCount == 0 && !loadingDirectory && restoreVisit == nil }

  @discardableResult
  func locate(_ record: TransferRecord, position: HistoryPosition = HistoryPosition()) -> Bool {
    guard record.upload, !record.path.isEmpty, canLocate else { return false }
    historyVisit = HistoryVisit(record: record, targetPath: directory.path, position: position, browsing: browsing,
      directory: directory, browser: browser, selected: selected, highlighted: highlighted)
    browsing = true
    selecting = false
    selected = []
    highlighted = nil
    reveal = record
    navigate(record.path, hidden: hidden || record.name.hasPrefix("."))
    // Keep the original scroll position independent, even for a same-folder lookup.
    browser.current = DirectoryNavigation.Visit(path: directory.path, hidden: hidden,
      order: browser.current.order)
    return true
  }

  var backVisitsDirectory: Bool {
    !loadingDirectory && !occupied && !browser.past.isEmpty
      && historyVisit?.targetPath.utf8.elementsEqual(directory.path.utf8) != true
  }

  func returnToHistory() -> HistoryPosition? {
    guard let visit = historyVisit else { return nil }
    historyVisit = nil
    highlighted = nil
    browsing = visit.browsing
    restoreVisit = visit
    restoreHistoryDirectory()
    return visit.position
  }

  // A download must finish against its original directory before we replace the listing.
  private func restoreHistoryDirectory() {
    guard let visit = restoreVisit, !loadingDirectory, !occupied, pendingCount == 0 else { return }
    restoreVisit = nil
    reveal = nil
    browser = visit.browser
    directory = visit.directory
    selected = visit.selected
    highlighted = visit.highlighted
    if browsing && !directory.path.isEmpty { refresh() }
  }

  enum DestinationChoice { case directory, media, documents }
  var destinationChoice: DestinationChoice?
  var browsing = false {
    didSet {
      if !browsing {
        highlighted = nil
        destinationChoice = nil
      }
    }
  }
  var receiveDirectoryPath: String?
  private var uploadFolder: String?
  var loadingDirectory = false
  private var refreshAfterLoad = false
  var canReceiveHere: Bool {
    !loadingDirectory && !directory.path.isEmpty && !(separator == "\\" && directory.path == "/")
  }
  func finishUploadPicker(_ result: Result<[URL], Error>, to path: String) -> Bool {
    guard !occupied, pendingCount == 0 else { return false }
    switch result {
    case .success(let urls): return enqueueUploads(urls, to: path)
    case .failure(let error):
      if let message = Self.pickerError(error, folder: false) { notice = message }
      return false
    }
  }

  @discardableResult
  func enqueueUploads(_ sources: [URL], to path: String) -> Bool {
    guard !occupied, pendingCount == 0, !sources.isEmpty, !path.isEmpty,
      !(separator == "\\" && path == "/")
    else { return false }
    uploadFolder = path
    uploads = sources
    next()
    return true
  }
  var selected = Set<RemoteFileID>()
  var selecting = false
  @ObservationIgnored var activeReview: DownloadReviewState?
  private struct Draft {
    let path: String
    let selected: Set<RemoteFileID>
    let review: DownloadReviewState
  }
  private var interruptedDraft: Draft?
  @ObservationIgnored weak var activeHistory: HistoryTracker?
  private var interruptedHistory: HistoryPosition?

  func takeHistoryRestore() -> HistoryPosition? {
    guard !directory.path.isEmpty else { return nil }
    defer { interruptedHistory = nil }
    return interruptedHistory
  }

  enum Retry { case browse, downloads, uploads }
  private var retry = Retry.browse
  private var recoveryTimeout: Task<Void, Never>?
  private var awaitingInitialDirectory = false
  var recovering: Bool { retry != .browse }

  private(set) var interruptedName: String?
  private var interruptedMedia = false
  private var pausedPart: (url: URL, inode: NSNumber)?
  private func inode(_ url: URL) -> NSNumber? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? NSNumber
  }
  struct RecoveryGroup {
    let path: String
    var uploads = [URL]()
    var media = [MediaSelection]()
    var uploadCount: Int { uploads.count + media.count }
    var downloads = [Hbb_FileEntry]()
    var batch: DownloadBatch?
  }
  var recoveryGroups: [RecoveryGroup] {
    var result = [RecoveryGroup]()
    var indices = [Data: Int]()
    var seenUploads = Set<[Data]>()
    var seenDownloads = Set<[Data]>()
    func add(_ source: Source, path: String, batch: DownloadBatch? = nil) {
      let key = Data(path.utf8)
      let index = indices[key] ?? result.count
      if index == result.count {
        indices[key] = index
        result.append(RecoveryGroup(path: path))
      }
      switch source {
      case .media(let item):
        result[index].media.append(item)
      case .upload(let url):
        if seenUploads.insert([key, Data(url.absoluteString.utf8)]).inserted {
          result[index].uploads.append(url)
        }
      case .download(let item):
        if let batch, batch.browser.current.path.utf8.elementsEqual(path.utf8) {
          // Prefer an interrupted queue over an older failure in the same folder.
          if result[index].batch == nil { result[index].batch = batch }
        }
        if seenDownloads.insert([key, Data(item.name.utf8)]).inserted {
          result[index].downloads.append(item)
        }
      }
    }
    let path = transferPath.isEmpty ? initial : transferPath
    for item in mediaQueue { add(.media(item), path: path) }
    for url in uploads { add(.upload(url), path: path) }
    for item in downloads { add(.download(item), path: path, batch: retryBatch ?? queuedBatch) }
    for failure in failures { add(failure.source, path: failure.path, batch: failure.batch) }
    return result
  }

  var interruptedSummary: [String] {
    var lines = ["本次已确认发送 \(sentCount) 项 · 已保存到手机 \(receivedCount) 项"]
    if let interruptedName { lines.append("未确认完成 · " + interruptedName) }
    let skip = interruptedName != nil && upload
    for item in mediaQueue.dropFirst(skip && interruptedMedia ? 1 : 0) {
      lines.append("等待发送 · " + item.name)
    }
    for url in uploads.dropFirst(skip && !interruptedMedia ? 1 : 0) {
      lines.append("等待发送 · " + url.lastPathComponent)
    }
    for item in downloads.dropFirst(interruptedName != nil && !upload ? 1 : 0) {
      lines.append("等待接收 · " + item.name)
    }
    for item in failures { lines.append("失败 · " + item.source.name + " · " + item.reason) }
    if let draft = interruptedDraft {
      lines.append("重新连接后继续选择下载文件 · 已选 \(draft.selected.count) 项")
    } else if lines.count > 1 {
      lines.append("重新连接后，可在原目录重新选择需要传输的文件。")
    }
    return lines
  }

  func interrupt() {
    if needsSaveLocation { return }
    if selecting, let activeReview, !directory.path.isEmpty, pendingCount == 0 {
      interruptedDraft = Draft(path: directory.path, selected: selected, review: activeReview.snapshot())
    }
    if let activeHistory { interruptedHistory = activeHistory.position }
    interruptedMedia = activeMedia != nil
    interruptedName = activeUpload?.lastPathComponent ?? activeDownload?.name
    if let activeMedia { mediaQueue.insert(activeMedia.source, at: 0) }
    else if let activeUpload { uploads.insert(activeUpload, at: 0) }
    if let activeDownload { downloads.insert(activeDownload, at: 0) }
    stop()
  }

  func reconnect(from previous: Files, choice: Retry, path: String? = nil) {
    // Browsing and transfer retries can point to different remote directories.
    // Until the first directory arrives, keep the last confirmed reconnect path.
    let browsePath = previous.directory.path.isEmpty ? previous.initial : previous.directory.path
    initial = browsePath
    receiveDirectoryPath = previous.receiveDirectoryPath
    browser = previous.browser
    browser.pending = nil
    defer {
      if let queuedBatch {
        browser = queuedBatch.browser
      } else if !initial.utf8.elementsEqual(browsePath.utf8) {
        browser.current = .init(path: initial, hidden: previous.hidden, order: previous.browser.current.order)
      }
      if choice == .downloads && downloads.contains(where: { $0.isHidden || $0.name.hasPrefix(".") }) {
        hidden = true
      }
    }
    browsing = previous.browsing
    retry = choice
    if choice == .browse {
      if let visit = previous.historyVisit {
        historyVisit = visit
        pendingHighlight = previous.highlighted ?? previous.pendingHighlight
      }
      if let draft = previous.interruptedDraft {
        initial = draft.path
        interruptedDraft = draft
        browsing = true
      } else if let position = previous.interruptedHistory {
        interruptedHistory = position
      }
      return
    }
    let groups = previous.recoveryGroups
    guard
      let group = groups.first(where: { group in
        if let path, !group.path.utf8.elementsEqual(path.utf8) { return false }
        return choice == .uploads ? group.uploadCount > 0 : !group.downloads.isEmpty
      })
    else { retry = .browse; return }
    browsing = true
    initial = group.path
    if choice == .uploads {
      uploads = group.uploads
      mediaQueue = group.media
      uploadFolder = group.path
    } else {
      downloads = group.downloads
      queuedBatch = group.batch
    }
    failures = previous.failures.filter { item in
      guard item.path.utf8.elementsEqual(initial.utf8) else { return true }
      switch item.source {
      case .media, .upload: return choice != .uploads
      case .download: return choice != .downloads
      }
    }
    let prior = previous.transferPath.isEmpty ? previous.initial : previous.transferPath
    func keep(_ source: Source, batch: DownloadBatch? = nil) {
      failures.append(
        FailedItem(
          source: source, path: prior, reason: "连接已断开", batch: batch,
          destination: previous.destination))
    }
    let same = initial.utf8.elementsEqual(prior.utf8)
    if choice != .uploads || !same {
      previous.uploads.forEach { keep(.upload($0)) }
      previous.mediaQueue.forEach { keep(.media($0)) }
    }
    if choice != .downloads || !same {
      previous.downloads.forEach { keep(.download($0), batch: previous.retryBatch ?? previous.queuedBatch) }
    }
  }

  func receiveDirectory(_ reply: Hbb_FileDirectory) throws {
    var d = reply
    // Some hosts send their home directory before the reply to our explicit ReadDir.
    if awaitingInitialDirectory {
      // Windows may normalize the spelling of a browse request. Never
      // relax the directory match for queued transfers or saved selections.
      guard initial.utf8.elementsEqual(d.path.utf8)
        || (!recovering && interruptedDraft == nil && sameBrowserPath(initial, d.path))
      else { return }
      awaitingInitialDirectory = false
    }
    // A fallback directory must never become the destination of a retried upload.
    if recovering && (initial.isEmpty || !initial.utf8.elementsEqual(d.path.utf8)) {
      throw Failure("无法确认原目录，请重新连接并选择目录")
    }
    loadingDirectory = false
    defer { drainRefresh() }
    if busy || paused { return }
    recoveryTimeout?.cancel()
    d.entries.removeAll { $0.entryType != .dirDrive && Self.nameError($0.name, windows: false) != nil }
    guard confirmVisit(&d) else { return }
    if let highlighted, !d.entries.contains(where: { $0.name.utf8.elementsEqual(highlighted.utf8) }) {
      self.highlighted = nil
    }
    if !directory.path.utf8.elementsEqual(d.path.utf8) {
      selected = []
    } else if !selected.isEmpty {
      selected.formIntersection(d.entries.filter(DownloadSelection.eligible).map(\.fileID))
    }
    let first = directory.path.isEmpty
    directory = d
    // Opening the picker before the login listing arrives must not commit
    // a destination if the user backs out without confirming.
    if first && destinationChoice == nil && receiveDirectoryPath == nil && canReceiveHere {
      receiveDirectoryPath = d.path
    }
    if first, let name = pendingHighlight {
      pendingHighlight = nil
      if sameBrowserPath(initial, d.path),
        d.entries.contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) {
        highlighted = name
        notice = "已定位 · " + name
      }
    }
    if let reveal {
      historyVisit?.targetPath = d.path
      browser.current.query = ""
      browser.current.filterOpen = false
      if d.entries.contains(where: { $0.name.utf8.elementsEqual(reveal.name.utf8) }) {
        highlighted = reveal.name
        notice = "已定位 · " + reveal.name
      } else {
        notice = "未找到文件，请检查文件是否已移动或删除"
      }
      self.reveal = nil
    }
    let choice = retry
    retry = .browse
    switch choice {
    case .downloads:
      let review = queuedBatch?.review?.snapshot() ?? DownloadReviewState()
      queuedBatch = nil
      let wanted = Set(downloads.map(\.fileID))
      downloads = []
      selected = Set(
        d.entries.filter { DownloadSelection.eligible($0) && wanted.contains($0.fileID) }.map(\.fileID))
      selecting = !selected.isEmpty
      if selecting {
        review.selectedOnly = true
        activeReview = review
      }
      notice = "已重选 \(selected.count) 项，\(wanted.count - selected.count) 项已不可用"
    case .uploads: next()
    case .browse:
      guard let draft = interruptedDraft else { return }
      interruptedDraft = nil
      guard draft.path.utf8.elementsEqual(d.path.utf8) else { return }
      let candidates = d.entries.filter(DownloadSelection.eligible)
      selected = draft.selected.intersection(candidates.map(\.fileID))
      let missing = draft.selected.count - selected.count
      if missing > 0 { notice = "已重选 \(selected.count) 项，\(missing) 项已不可用" }
      guard !candidates.isEmpty else { return }
      let review = draft.review.snapshot()
      if selected.isEmpty { review.selectedOnly = false }
      activeReview = review
      selecting = true
    }
  }
  var pendingCount: Int { downloads.count + uploads.count + mediaQueue.count + (busy ? 1 : 0) }
  var occupied: Bool { busy || paused || recovering || loadingMedia }
  func pauseQueue() {
    guard !saving, !needsSaveLocation, pendingCount > 0 else { return }
    if paused {
      paused = false
      wakeUpload()
      next()
      return
    }
    paused = true
    stopReadingMedia()
    if busy, !upload, let entry = activeDownload {
      action(.with { $0.cancel.id = job })
      queuedBatch = retryBatch
      downloads.insert(entry, at: 0)
      stop()
    }
  }
  var overwrite = false
  var serial: Int32 = 0
  var job: Int32 = 0
  var checkpoint: URL?
  var filename = ""
  private var historyStore: TransferHistory
  var history: [TransferRecord] { historyStore.records }

  init(history: [TransferRecord] = []) {
    historyStore = TransferHistory(records: history)
  }
  var resumeKey = ""
  private var resumeValue = ""
  private var receivedDigest = false
  var resumableProgress: Bool {
    guard progress > 0, progress <= UInt64(UInt32.max) else { return false }
    if upload { return !resumeKey.isEmpty }
    if paused && !busy {
      guard let pausedPart else { return false }
      return inode(pausedPart.url) == pausedPart.inode
    }
    return checkpoint != nil && !saving
  }
  var matching = false
  var offset: UInt32 = 0
  var modified: UInt64 = 0
  var preparing: Task<Void, Never>?
  var downloads: [Hbb_FileEntry] = []
  var uploads: [URL] = []
  var upload = false
  var progress: UInt64 = 0
  var size: UInt64 = 0
  var saved: URL?
  var temp: URL?
  var file: FileHandle?
  var sending: Task<Void, Never>?
  var separator: String { owner?.peer.platform.lowercased() == "windows" ? "\\" : "/" }
  func start(_ session: Session) {
    owner = session
    historyStore = TransferHistory.shared(scope: scope)
    awaitingInitialDirectory = !initial.isEmpty
    if awaitingInitialDirectory {
      recoveryTimeout = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(20)) } catch { return }
        if self?.awaitingInitialDirectory == true { self?.owner?.finish("核对原目录超时") }
      }
    }
    list(initial)
  }
  func action(_ a: Hbb_FileAction) { owner?.post(.with { $0.fileAction = a }) }
  func response(_ r: Hbb_FileResponse) { owner?.post(.with { $0.fileResponse = r }) }
  func list(_ path: String, includeHidden: Bool? = nil) {
    loadingDirectory = true
    action(
      .with {
        $0.readDir.path = path
        $0.readDir.includeHidden = includeHidden ?? hidden
      })
  }
  // ReadDir replies share id 0. Keep a single request in flight so a late
  // transfer completion cannot replace the result of a navigation.
  func refresh() {
    refreshAfterLoad = true
    drainRefresh()
  }
  func drainRefresh() {
    if restoreVisit != nil {
      restoreHistoryDirectory()
      return
    }
    // Directory replies are discarded during transfers. Keep remote changes
    // pending until the queue finishes, including cancellation or a failed last item.
    guard refreshAfterLoad, !loadingDirectory, pendingCount == 0 else { return }
    refreshAfterLoad = false
    if !directory.path.isEmpty { list(directory.path) }
  }
  func hostPath(_ path: String) -> String {
    separator == "\\" && path != "/" ? path.replacingOccurrences(of: "/", with: "\\") : path
  }
  func child(_ name: String, in folder: String? = nil) -> String {
    let path = hostPath(folder ?? directory.path)
    if separator == "\\", path == "/" { return name }
    return path + (path.hasSuffix(separator) ? "" : separator) + name
  }
  nonisolated static func nameError(_ name: String, windows: Bool) -> String? {
    guard !["", ".", ".."].contains(name), !name.contains("/"), !name.contains("\\"),
      !name.contains("\0")
    else { return "文件名无效" }
    guard windows else { return nil }
    if name.hasSuffix(" ") || name.hasSuffix(".") { return "Windows 文件名末尾不能是空格或句点" }
    for c in name.unicodeScalars {
      if c.value < 32 { return "Windows 文件名不能包含控制字符" }
      if "<>:\"|?*".unicodeScalars.contains(c) { return "Windows 文件名不能包含「\(c)」" }
    }
    let stem = String(name.prefix { $0 != "." })
    if stem.range(
      of: #"(?i)^(CON|PRN|AUX|NUL|(?:COM|LPT)[1-9¹²³]) *$"#, options: .regularExpression) != nil
    {
      return "这是 Windows 保留的设备名称"
    }
    return nil
  }
  func editError(_ name: String, replacing previous: String?) -> String? {
    let windows = separator == "\\"
    if let error = Self.nameError(name, windows: windows) { return error }
    if directory.entries.contains(where: {
      previous?.utf8.elementsEqual($0.name.utf8) != true
        && ($0.name.utf8.elementsEqual(name.utf8)
          || (windows && $0.name.compare(name, options: [.caseInsensitive, .literal]) == .orderedSame))
    }) {
      return "当前目录已有同名文件或文件夹"
    }
    return nil
  }
  static func enteredDirectory(_ value: String, windows: Bool) -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard windows, trimmed.count > 2, trimmed.first == "\"", trimmed.last == "\"" else {
      return value
    }
    return String(trimmed.dropFirst().dropLast())
  }
  static func parentDirectory(_ path: String, windows: Bool) -> String {
    let separator: Character = windows ? "\\" : "/"
    var dir = windows ? path.replacingOccurrences(of: "/", with: "\\") : path
    while dir.last == separator { dir.removeLast() }
    guard let cut = dir.lastIndex(of: separator), cut != dir.startIndex else { return "/" }
    let parent = String(dir[..<cut])
    if windows {
      if dir.hasPrefix("\\\\"), !parent.dropFirst(2).contains(separator) { return "/" }
      if parent.count == 2 && parent.last == ":" { return parent + "\\" }
    }
    return parent
  }
  func stop() {
    pendingSave = nil
    exporting?.cancel()
    exporting = nil
    recoveryTimeout?.cancel()
    awaitingInitialDirectory = false
    stopReadingMedia()
    activeMedia = nil
    activeUpload = nil
    activeDownload = nil
    preparing?.cancel()
    preparing = nil
    sending?.cancel()
    sending = nil
    wakeUpload()
    try? file?.close()
    file = nil
    if let temp {
      if !upload, let checkpoint, progress > 0 {
        let sourceID = paused ? inode(temp) : nil
        storePart(temp, checkpoint)
        if let sourceID, inode(checkpoint) == sourceID {
          pausedPart = (checkpoint, sourceID)
        }
      }
      try? FileManager.default.removeItem(at: temp)
    }
    checkpoint = nil
    offset = 0
    matching = false
    temp = nil
    busy = false
    if pendingCount == 0 {
      paused = false
      drainRefresh()
    }
    overwrite = false
  }
  func next() {
    guard !occupied, owner?.ready == true else { return }
    if !downloads.isEmpty {
      retryBatch = queuedBatch
      if let retryBatch { retryPath = retryBatch.browser.current.path }
      if downloads.count == 1 { queuedBatch = nil }
      download(downloads.removeFirst())
    } else if !uploads.isEmpty {
      retryPath = uploadFolder
      send(uploads.removeFirst())
    } else if let item = mediaQueue.first {
      retryPath = uploadFolder
      readMedia(item)
    }
  }
  private func forgetUpload() {
    if upload && !resumeKey.isEmpty {
      if UserDefaults.standard.string(forKey: resumeKey) == resumeValue {
        UserDefaults.standard.removeObject(forKey: resumeKey)
      }
      resumeKey = ""
      resumeValue = ""
    }
  }

  func skipUpload(job expected: Int32) {
    guard busy, upload, job == expected, sending == nil else { return }
    action(.with { $0.cancel.id = job })
    finishSkippedUpload()
  }

  private func finishSkippedUpload() {
    forgetUpload()
    retryBatch = nil
    retryPath = nil
    if noUploads { uploadFolder = nil; paused = false }
    stop()
    notice = "已跳过"
    next()
  }

  func cancel() {
    if let pausedPart, inode(pausedPart.url) == pausedPart.inode {
      try? FileManager.default.removeItem(at: pausedPart.url)
    }
    pausedPart = nil
    checkpoint = nil
    if busy { forgetUpload() }
    destination = nil
    uploadFolder = nil
    retry = .browse
    queuedBatch = nil
    retryBatch = nil
    retryPath = nil
    paused = false
    downloads = []
    uploads = []
    mediaQueue = []
    if busy && preparing == nil && !needsSaveLocation && !saving {
      action(.with { $0.cancel.id = job })
    }
    stop()
  }
  func begin(_ name: String, _ length: UInt64, _ up: Bool) throws {
    guard !busy else { throw Failure("已有传输") }
    if let error = Self.nameError(name, windows: up && separator == "\\") { throw Failure(error) }
    serial += 1
    job = serial
    resumeKey = ""
    resumeValue = ""
    receivedDigest = false
    upload = up
    size = length
    progress = 0
    filename = name
    notice = name
    busy = true
    saved = nil
  }
  func download(_ entry: Hbb_FileEntry) {
    guard !busy else { return }
    singleDownload = retryBatch == nil
    // Preserve the source directory while a provider is choosing or saving a local copy.
    retryPath = transferPath
    do {
      try begin(entry.name, entry.size, false)
      activeDownload = entry
      let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let url = folder.appending(path: entry.name)
      temp = url
      try Data().write(to: url)
      file = try FileHandle(forWritingTo: url)
      action(
        .with {
          $0.send.id = job
          $0.send.path = child(entry.name, in: transferPath)
        })
    } catch {
      failed(error.localizedDescription, source: .download(entry))
    }
  }
  func send(_ url: URL) {
    guard !busy else { return }
    do { try begin(url.lastPathComponent, 0, true) } catch {
      failed(error.localizedDescription, source: .upload(url))
      return
    }
    activeUpload = url
    let copy = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let id = job
    preparing = Task {
      do {
        try await waitForUpload(id)
        let resume = owner?.supportsUploadResume == true
        let worker = Task.detached(priority: .utility) {
          try Self.copySource(url, copy, fingerprint: resume)
        }
        let hash = try await withTaskCancellationHandler(
          operation: { try await worker.value }, onCancel: { worker.cancel() })
        // A file provider can finish while the user has the queue paused.
        // Do not announce the file or request an overwrite decision until resume.
        try await waitForUpload(id)
        guard id == job, busy else { throw CancellationError() }
        temp = copy
        let attrs = try copy.resourceValues(forKeys: [
          .fileSizeKey, .contentModificationDateKey, .isRegularFileKey,
        ])
        guard let length = attrs.fileSize, attrs.isRegularFile == true else {
          throw Failure("请选择普通文件")
        }
        size = UInt64(length)
        let now = UInt64(Date().timeIntervalSince1970)
        modified = now
        if let hash {
          resumeKey = "upload." + Self.digest(scope + "\0" + child(filename, in: transferPath))
          let version = UploadVersion(hash: hash, previous: UserDefaults.standard.string(forKey: resumeKey),
            now: now, original: UInt64(max(0, attrs.contentModificationDate?.timeIntervalSince1970 ?? 0)))
          modified = version.modified
          matching = version.matching
          resumeValue = version.value
          UserDefaults.standard.set(resumeValue, forKey: resumeKey)
        }
        file = try FileHandle(forReadingFrom: copy)
        preparing = nil
        let entry = Hbb_FileEntry.with {
          $0.name = filename
          $0.entryType = .file
          $0.size = size
          $0.modifiedTime = modified
        }
        action(
          .with {
            $0.receive.id = id
            $0.receive.path = transferPath
            $0.receive.files = [entry]
            $0.receive.totalSize = size
          })
        response(
          .with {
            $0.digest.id = id
            $0.digest.fileSize = size
            $0.digest.lastModified = modified
            $0.digest.isResume = matching
          })
      } catch {
        try? FileManager.default.removeItem(at: copy)
        if !Task.isCancelled && id == job {
          failed(error.localizedDescription)
        }
      }
    }
  }
  func confirm(_ start: UInt32 = 0) {
    guard busy, upload, !paused, file != nil, sending == nil, start == 0 || start == offset else { return }
    do { try file?.seek(toOffset: UInt64(start)) } catch {
      failed(error.localizedDescription, cancelRemote: true)
      return
    }
    progress = UInt64(start)
    action(
      .with {
        $0.sendConfirm.id = job
        $0.sendConfirm.offsetBlk = start
      })
    stream()
  }
  func stream(skipPayload: Bool = false) {
    guard let file, let owner, sending == nil else { return }
    let id = job
    let previous = owner.writer
    sending = Task {
      await previous?.value
      do {
        // A matching file needs no blocks, but the host still waits for Done to
        // release its write job and acknowledge the transfer.
        while !skipPayload && !Task.isCancelled {
          try await waitForUpload(id)
          let block: Data
          do { block = try file.read(upToCount: 65536) ?? Data() } catch {
            failed(error.localizedDescription, cancelRemote: true)
            return
          }
          try await owner.wire.send(
            Hbb_Message.with {
              $0.fileResponse.block.id = id
              $0.fileResponse.block.data = block
            })
          try Task.checkCancellation()
          progress += UInt64(block.count)
          if block.isEmpty { break }
        }
        try await waitForUpload(id)
        try await owner.wire.send(
          Hbb_Message.with {
            $0.fileResponse.done.id = id
            $0.fileResponse.done.fileNum = 1
          })
      } catch {
        if !Task.isCancelled { owner.finish(error.localizedDescription) }
      }
    }
  }
  func handle(_ msg: Hbb_Message) throws {
    if case .sendConfirm(let c) = msg.fileAction.union, busy, upload, c.id == job {
      guard sending == nil, !overwrite else { return }
      guard c.fileNum == 0 else {
        failed("文件序号无效", cancelRemote: true)
        return
      }
      stream(skipPayload: c.skip)
      return
    }
    switch msg.fileResponse.union {
    case .dir(let d) where d.id == 0: try receiveDirectory(d)
    case .error(let e):
      if e.id == job && (needsSaveLocation || saving) { return }
      notice = e.error
      if recovering || awaitingInitialDirectory { throw Failure(e.error) }
      if pendingEdit?.id == e.id { pendingEdit = nil }
      if e.id == 0 { directoryError(e.error) }
      if busy, e.id == job { failed(e.error) }
    case .digest(let d) where busy && d.id == job && !needsSaveLocation && !saving:
      if upload {
        guard sending == nil else { return }
        offset = 0
        if matching, d.isIdentical, d.fileNum == 0, d.lastModified == modified, d.fileSize == size,
          d.transferredSize <= size
        {
          offset = UInt32(exactly: d.transferredSize) ?? 0
        }
        overwrite = true
      } else {
        guard !receivedDigest, progress == 0 else { return }
        guard d.fileNum == 0 else {
          failed("文件序号无效", cancelRemote: true)
          return
        }
        receivedDigest = true
        size = d.fileSize
        do { try restore(d) } catch {
          failed(error.localizedDescription, cancelRemote: true)
          return
        }
        confirmDownload()
      }
    case .block(let b) where busy && !upload && b.id == job && !needsSaveLocation && !saving:
      do {
        guard b.fileNum == 0 else { throw Failure("文件序号无效") }
        let bytes = try unpack(b.data, b.compressed)
        guard progress <= size, UInt64(bytes.count) <= size - progress else {
          throw Failure("远端文件已改变")
        }
        guard let file else { throw Failure("下载临时文件不可用") }
        try file.write(contentsOf: bytes)
        progress += UInt64(bytes.count)
      } catch {
        // A bad block invalidates the staged version, not the file session.
        // Do not resume a retry from a prefix of a possibly changed file.
        checkpoint = nil
        failed(error.localizedDescription, cancelRemote: true)
      }
    case .done(let d):
      if finishEdit(d.id) { return }
      if busy, d.id == job {
        guard !saving && !needsSaveLocation else { return }
        if !upload {
          guard progress == size else {
            failed("接收长度不完整")
            return
          }
          do {
            try file?.close()
            file = nil
            guard let source = temp else { throw Failure("下载临时文件不可用") }
            if let destination {
              export(source, to: destination)
              return
            }
            let folder = URL.documentsDirectory.appending(path: "Downloads").appending(
              path: source.deletingLastPathComponent().lastPathComponent)
            let final = folder.appending(path: filename)
            do {
              try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
              try FileManager.default.moveItem(at: source, to: final)
            } catch {
              guard singleDownload, FileManager.default.fileExists(atPath: source.path) else {
                throw error
              }
              pendingSave = PendingSave(source)
              temp = nil
              checkpoint = nil
              notice = "无法写入手机下载目录，请选择保存位置"
              return
            }
            saved = final
            temp = nil
          } catch {
            failed(error.localizedDescription)
            return
          }
        }
        completed()
        next()
      } else {
        refresh()
      }
    default: break
    }
  }
  private func export(_ source: URL, to target: DownloadTarget) {
    let name = filename
    let id = job
    notice = "正在保存 · " + saveName
    let staged = pendingSave ?? PendingSave(source)
    // A single-file export is local from this point on. Retain it even if the
    // connection drops mid-copy. Multi-file batches must advance past a failed item.
    let onlyItem = singleDownload || destination?.rename != nil || (batch === retryBatch && batchTotal == 1)
    if downloads.isEmpty && onlyItem {
      pendingSave = staged
      checkpoint = nil
    }
    temp = nil
    exporting = Task {
      let copy = Task.detached(priority: .utility) {
        try target.save(staged.source, original: name)
      }
      do {
        let output = try await withTaskCancellationHandler(
          operation: { try await copy.value }, onCancel: { copy.cancel() })
        guard !Task.isCancelled, job == id else { return }
        completed(output)
        if owner?.ready == true { next() }
      } catch {
        guard !Task.isCancelled, job == id else { return }
        if needsSaveLocation {
          exporting = nil
          notice = "保存失败，请重新选择位置 · " + error.localizedDescription
        } else {
          failed(error.localizedDescription)
        }
      }
    }
  }
  private func completed(_ output: DownloadTarget.Output? = nil) {
    forgetUpload()
    record(output)
    if upload {
      sentCount += 1
      refreshAfterLoad = true
    } else {
      receivedCount += 1
      if let batch, retryBatch === batch { batchSaved += 1 }
    }
    retryBatch = nil
    retryPath = nil
    if downloads.isEmpty { destination = nil }
    if noUploads { uploadFolder = nil }
    notice =
      output.map { "已保存 · " + $0.url.lastPathComponent } ?? (upload ? "已上传" : "下载完成，可分享或存储到文件")
    stop()
  }
  func confirmDownload() {
    action(
      .with {
        $0.sendConfirm.id = job
        $0.sendConfirm.offsetBlk = UInt32(progress)
      })
  }
}

final class HistoryTracker {
  var position = HistoryPosition()
  var applied = false
}

struct HistoryPosition {
  var upload: Bool? = true
  var fromQueue = false
  var query = ""
  var top: UUID?
  var clipped: CGFloat = 0
  var height: CGFloat = 0

  func anchor(viewHeight: CGFloat) -> UnitPoint {
    let range = viewHeight - height
    return UnitPoint(x: 0.5, y: range > 0 ? -clipped / range : 0)
  }
}

struct TransferRecord: Codable, Identifiable {
  let id: UUID
  let name: String
  let path: String
  let upload: Bool
  let size: UInt64
  let date: Date
  let folder: String?
  var externalFolder: String? = nil
  var bookmark: Data? = nil
  var location: String { upload ? path : externalFolder ?? "Downloads" }
  func matches(_ term: RemoteSearch) -> Bool {
    if term.lower.isEmpty { return true }
    let dir = location
    let full = dir + (dir.isEmpty || dir.hasSuffix("/") || dir.hasSuffix("\\") ? "" : "/") + name
    return term.matches(full.replacingOccurrences(of: "\\", with: "/"))
  }
  var url: URL? {
    if let bookmark {
      var stale = false
      return try? URL(
        resolvingBookmarkData: bookmark, options: .withoutUI, relativeTo: nil,
        bookmarkDataIsStale: &stale)
    }
    guard let folder, UUID(uuidString: folder) != nil, !name.contains("/"), name != ".",
      name != ".."
    else { return nil }
    let final = URL.documentsDirectory.appending(path: "Downloads").appending(path: folder)
      .appending(path: name)
    if FileManager.default.fileExists(atPath: final.path) { return final }
    let path = FileManager.default.temporaryDirectory.appending(path: folder).appending(path: name)
    return FileManager.default.fileExists(atPath: path.path) ? path : nil
  }
}
extension Files {
  static func digest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
  }
  var scope: String {
    Self.digest(
      [
        owner?.account.base.absoluteString ?? "", owner?.account.welcome?.deviceId ?? "",
        owner?.device.id ?? "",
      ].joined(separator: "\0"))
  }
  func record(_ output: DownloadTarget.Output? = nil) {
    historyStore.prepend(
      TransferRecord(
        id: UUID(), name: output?.url.lastPathComponent ?? filename, path: transferPath,
        upload: upload, size: size, date: Date(),
        folder: saved?.deletingLastPathComponent().lastPathComponent,
        externalFolder: output?.url.deletingLastPathComponent().lastPathComponent,
        bookmark: output?.bookmark))
  }
  func restore(_ digest: Hbb_FileTransferDigest) throws {
    guard owner?.supportsDownloadResume == true, digest.fileNum == 0, progress == 0,
      let temp, digest.lastModified > 0 else { return }
    let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(
      path: "MeetDeskParts")
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    } catch { return }
    let key = Self.digest(
      [scope, child(filename, in: transferPath), String(size), String(digest.lastModified)].joined(
        separator: "\0"))
    let slot = folder.appending(path: key)
    checkpoint = slot
    pausedPart = nil
    guard
      let attrs = try? slot.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
      ]), attrs.isRegularFile == true, attrs.isSymbolicLink == false,
      let count = attrs.fileSize, let date = attrs.contentModificationDate
    else { return }
    guard count > 0, UInt64(count) <= min(size, UInt64(UInt32.max)),
      date.timeIntervalSinceNow > -172800
    else {
      unlink(slot.path)
      return
    }
    // Keep the empty download open if the cache entry disappears before we claim it.
    guard rename(slot.path, temp.path) == 0 else { return }
    try file?.close()
    let restored = try FileHandle(forWritingTo: temp)
    file = restored
    let length = try restored.seekToEnd()
    guard length == UInt64(count) else {
      try restored.truncate(atOffset: 0)
      try restored.seek(toOffset: 0)
      return
    }
    progress = length
    notice = "已恢复下载 · " + filename + " · " + String(progress) + " 字节"
  }
  func storePart(_ temp: URL, _ slot: URL) {
    let fm = FileManager.default
    guard let length = try? temp.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      length > 0, UInt64(length) == progress, progress <= min(size, UInt64(UInt32.max))
    else { return }
    if let existing = try? slot.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]
    ),
      let bytes = existing.fileSize, bytes >= length, UInt64(bytes) <= size,
      let date = existing.contentModificationDate, date.timeIntervalSinceNow > -172800
    {
      return
    }
    guard rename(temp.path, slot.path) == 0 else { return }
    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: slot.path)
    let paths =
      (try? fm.contentsOfDirectory(
        at: slot.deletingLastPathComponent(),
        includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    let dated = paths.map {
      (
        $0,
        (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
          ?? .distantPast
      )
    }.sorted { $0.1 > $1.1 }
    for (i, item) in dated.enumerated() where i >= 8 || item.1.timeIntervalSinceNow < -172800 {
      try? fm.removeItem(at: item.0)
    }
  }
  nonisolated static func copySource(_ url: URL, _ destination: URL, fingerprint: Bool) throws -> String? {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    // The provider may materialize a cloud item or return a different URL during the read.
    try Task.checkCancellation()
    var coordination: NSError?
    var result: Result<Void, Error>?
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordination) { source in
      result = Result {
        try Task.checkCancellation()
        guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
          throw Failure("请选择普通文件")
        }
        try FileManager.default.copyItem(at: source, to: destination)
      }
    }
    guard let result else {
      if let coordination { throw coordination }
      throw Failure("文件提供方不可用")
    }
    try result.get()
    try Task.checkCancellation()
    guard fingerprint else { return nil }
    let input = try FileHandle(forReadingFrom: destination)
    defer { try? input.close() }
    var sha = SHA256()
    while let bytes = try input.read(upToCount: 1024 * 1024), !bytes.isEmpty {
      try Task.checkCancellation()
      sha.update(data: bytes)
    }
    return Data(sha.finalize()).base64EncodedString()
  }
}
