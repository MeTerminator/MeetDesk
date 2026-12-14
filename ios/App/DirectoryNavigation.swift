import Foundation

struct DirectoryNavigation {
  // Scroll updates should not invalidate and re-sort the whole directory.
  final class Position {
    var top: String?
    var index = 0
    var clipped: CGFloat = 0
    var height: CGFloat = 0
  }

  struct Visit {
    var path: String
    var query = ""
    var filterOpen = false
    var hidden = false
    var order = FileOrder.ascending
    let position = Position()
  }

  enum Direction { case open, back, forward }
  struct Edit {
    let id: Int32
    let path: String
    let query: String
    let name: String
  }
  struct Request {
    var edit: Edit?
    let target: String
    let direction: Direction
    let departure: Visit
    let hidden: Bool
    var filename: String?
    var readError: String?
  }

  var current = Visit(
    path: "",
    order: FileOrder(rawValue: UserDefaults.standard.integer(forKey: FileOrder.key)) ?? .ascending)
  var past = [Visit]()
  var future = [Visit]()
  var pending: Request?

  mutating func begin(
    _ target: String, from directory: Hbb_FileDirectory, direction: Direction,
    hidden: Bool?, address: Bool, windows: Bool
  ) {
    var departure = current
    departure.path = directory.path
    var request = Request(
      target: target, direction: direction, departure: departure,
      hidden: hidden ?? current.hidden)
    if address {
      let path = windows ? target.replacingOccurrences(of: "/", with: "\\") : target
      let slash: Character = windows ? "\\" : "/"
      let absolute = path.first == slash || (windows && path.dropFirst().hasPrefix(":\\"))
      if absolute, let cut = path.lastIndex(of: slash), path.last != slash {
        request.filename = String(path[path.index(after: cut)...])
      }
    }
    pending = request
  }

  mutating func commit(_ path: String) {
    guard let request = pending else { return }
    pending = nil
    let previous = request.departure
    switch request.direction {
    case .back:
      guard let visit = past.popLast() else { return }
      future.append(previous)
      current = visit
    case .forward:
      guard let visit = future.popLast() else { return }
      past.append(previous)
      current = visit
    case .open:
      if !previous.path.utf8.elementsEqual(path.utf8) {
        if !previous.path.isEmpty {
          if past.count >= 64 { past.removeFirst() }
          past.append(previous)
        }
        future.removeAll()
        current = Visit(path: path, order: previous.order)
      }
      current.hidden = request.hidden
    }
  }
}

extension Files {
  private func canEdit(_ entry: Hbb_FileEntry?, at path: String) -> Bool {
    guard !occupied, pendingCount == 0, canReceiveHere,
      path.utf8.elementsEqual(directory.path.utf8),
      entry.map({ original in
        original.canManage && directory.entries.contains {
          $0.name.utf8.elementsEqual(original.name.utf8) && $0 == original
        }
      }) ?? true else {
      notice = "目录已更新或正在传输，请重新选择"
      return false
    }
    return true
  }

  func submitName(_ name: String, replacing entry: Hbb_FileEntry?, at path: String) {
    guard canEdit(entry, at: path), entry?.name.utf8.elementsEqual(name.utf8) != true else { return }
    if let error = editError(name, replacing: entry?.name) {
      notice = error
      return
    }
    serial += 1
    pendingEdit = DirectoryNavigation.Edit(id: serial, path: path, query: browser.current.query, name: name)
    action(.with {
      if let entry {
        $0.rename.id = serial
        $0.rename.path = child(entry.name, in: path)
        $0.rename.newName = name
      } else {
        $0.create.id = serial
        $0.create.path = child(name, in: path)
      }
    })
  }

  func removeEntry(_ entry: Hbb_FileEntry, at path: String) {
    guard canEdit(entry, at: path) else { return }
    serial += 1
    action(.with {
      if entry.isDirectory {
        $0.removeDir.id = serial
        $0.removeDir.path = child(entry.name, in: path)
      } else {
        $0.removeFile.id = serial
        $0.removeFile.path = child(entry.name, in: path)
      }
    })
  }

  func finishEdit(_ id: Int32) -> Bool {
    guard let edit = pendingEdit, edit.id == id else { return false }
    pendingEdit = nil
    guard browsing, !loadingDirectory, !occupied, pendingCount == 0,
      directory.path.utf8.elementsEqual(edit.path.utf8), browser.current.query.utf8.elementsEqual(edit.query.utf8)
    else { return false }
    highlighted = nil
    navigate(edit.path, hidden: hidden || edit.name.hasPrefix("."))
    browser.pending?.edit = edit
    return true
  }

  func navigate(
    _ path: String, direction: DirectoryNavigation.Direction = .open,
    hidden: Bool? = nil, address: Bool = false
  ) {
    guard !occupied, !loadingDirectory else { return }
    browser.begin(
      path, from: directory, direction: direction, hidden: hidden, address: address,
      windows: separator == "\\")
    list(path, includeHidden: browser.pending?.hidden)
  }

  func revisit(backward: Bool) {
    guard let visit = backward ? browser.past.last : browser.future.last else { return }
    navigate(visit.path, direction: backward ? .back : .forward, hidden: visit.hidden)
  }

  func directoryError(_ reason: String) {
    if let request = browser.pending, request.filename != nil, request.readError == nil {
      browser.pending?.readError = reason
      list(Self.parentDirectory(request.target, windows: separator == "\\"), includeHidden: true)
      return
    }
    notice = browser.pending?.readError ?? reason
    browser.pending = nil
    reveal = nil
    loadingDirectory = false
    drainRefresh()
  }

  // An absolute file path can produce an error first. Only a file in its confirmed
  // parent may turn that error into a successful navigation.
  func confirmVisit(_ reply: inout Hbb_FileDirectory) -> Bool {
    guard let request = browser.pending else { return true }
    let windows = separator == "\\"
    func same(_ a: String, _ b: String) -> Bool {
      if !windows { return a.utf8.elementsEqual(b.utf8) }
      return a.replacingOccurrences(of: "/", with: "\\").compare(
        b.replacingOccurrences(of: "/", with: "\\"), options: [.literal, .caseInsensitive]) == .orderedSame
    }
    var located: Hbb_FileEntry?
    if let error = request.readError, let filename = request.filename {
      let parent = Self.parentDirectory(request.target, windows: windows)
      guard same(reply.path, parent) else {
        directoryError(error)
        return false
      }
      let files = reply.entries.filter(DownloadSelection.eligible)
      located =
        files.first { $0.name.utf8.elementsEqual(filename.utf8) }
        ?? files.first { same($0.name, filename) }
      guard located != nil else {
        directoryError(error)
        return false
      }
    } else if (request.direction != .open || reveal != nil || request.edit != nil)
      && !same(reply.path, request.target) {
      directoryError("无法确认目标目录")
      return false
    }
    if !same(directory.path, reply.path) { highlighted = nil }
    browser.commit(reply.path)
    if let edit = request.edit, browsing, browser.current.query.utf8.elementsEqual(edit.query.utf8) {
      guard let entry = reply.entries.first(where: { same($0.name, edit.name) }) else {
        notice = "电脑目录中找不到原文件 · " + edit.name
        return true
      }
      let term = edit.query.trimmingCharacters(in: .whitespacesAndNewlines)
      if !entry.matchesName(term) {
        browser.current.query = entry.name
      }
      highlighted = entry.name
      notice = "已定位 · " + entry.name
    } else if let located {
      if located.isHidden || located.name.hasPrefix(".") { hidden = true }
      if !hidden { reply.entries.removeAll { $0.isHidden } }
      let query = browser.current.query.trimmingCharacters(in: .whitespacesAndNewlines)
      if !located.matchesName(query) { browser.current.query = "" }
      highlighted = located.name
      notice = "已定位 · " + located.name
    } else {
      notice = ""
    }
    return true
  }
}
