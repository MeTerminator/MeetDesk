import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Match Android's String.trim(), Locale.ROOT lowercase and literal substring search.
/// Files and application labels can have canonically equivalent but distinct spellings.
struct RemoteSearch {
  private static let spaces = CharacterSet(charactersIn: "\u{0}"..." ")
  let text: String
  let lower: String

  init(_ query: String) {
    text = query.trimmingCharacters(in: Self.spaces)
    // NSString preserves Android's context-sensitive final sigma, including before ".txt".
    lower = (text as NSString).lowercased
  }

  func matches(_ value: String) -> Bool {
    if lower.isEmpty { return true }
    let candidate = (value as NSString).lowercased as NSString
    return candidate.range(of: lower, options: .literal).location != NSNotFound
  }

  static func path(_ query: String) -> Self {
    Self(query.replacingOccurrences(of: "\\", with: "/"))
  }
}

/// One cache per signed-in account. Only validated, bounded JPEGs enter the cache.
actor WallpaperStore {
  struct Key: Hashable {
    let device: String
    let version: String
  }

  private var recent = [(version: String, image: CGImage)]()
  private var pending = [Key: Task<CGImage?, Never>]()

  // Match Android's two wallpaper workers. The account's session also carries
  // device refreshes and desktop grants, which should not queue behind a grid of covers.
  private let limit = 2
  private var waiting = [(id: UUID, wake: CheckedContinuation<Void, Never>)]()

  private func cancelWait(_ id: UUID) {
    guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
    waiting.remove(at: index).wake.resume()
  }

  private func waitForDownload() async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { waiting.append((id, $0)) }
    } onCancel: {
      Task { await self.cancelWait(id) }
    }
  }

  static func decode(_ data: Data, version: String) -> CGImage? {
    guard let bytes = Data(base64Encoded: data),
      SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == version,
      let source = CGImageSourceCreateWithData(bytes as CFData, nil),
      CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
      let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = metadata[kCGImagePropertyPixelWidth] as? Int,
      let height = metadata[kCGImagePropertyPixelHeight] as? Int,
      (1...640).contains(width), (1...640).contains(height)
    else { return nil }
    return CGImageSourceCreateImageAtIndex(
      source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
  }

  private func load(_ key: Key, fetch: @escaping () async throws -> Data) async -> CGImage? {
    defer {
      // A queued card may now be cached or cancelled. Pass the slot on in either case.
      if pending.count < limit && !waiting.isEmpty { waiting.removeFirst().wake.resume() }
    }
    var triedSharedVersion = false
    while true {
      guard !Task.isCancelled else { return nil }
      if let index = recent.firstIndex(where: { $0.version == key.version }) {
        let entry = recent.remove(at: index)
        recent.append(entry)
        return entry.image
      }
      if let task = pending[key] { return await task.value }
      // A version is a verified SHA-256 digest. Cards on the same account
      // can share an in-flight image, but a failed device URL is not shared.
      if !triedSharedVersion, let other = pending.first(where: { $0.key.version == key.version }) {
        triedSharedVersion = true
        if let image = await other.value.value { return image }
        continue
      }
      if pending.count < limit { break }
      await waitForDownload()
    }
    let task = Task<CGImage?, Never> {
      guard let data = try? await fetch() else { return nil }
      return Self.decode(data, version: key.version)
    }
    pending[key] = task
    let image = await task.value
    pending[key] = nil
    if let image {
      recent.removeAll { $0.version == key.version }
      recent.append((key.version, image))
      if recent.count > 4 { recent.removeFirst() }
    }
    return image
  }

  func image(_ key: Key, fetch: @escaping () async throws -> Data) async -> CGImage? {
    guard !Task.isCancelled, key.version.utf8.count == 64 else { return nil }
    if let image = await load(key, fetch: fetch) { return Task.isCancelled ? nil : image }
    // A version can reach the device list just before the wallpaper is available.
    do { try await Task.sleep(for: .milliseconds(1500)) } catch { return nil }
    guard !Task.isCancelled else { return nil }
    let image = await load(key, fetch: fetch)
    return Task.isCancelled ? nil : image
  }
}

struct DeviceLayout {
  let wide: Bool
  let cover: CGSize
  static func columns(width: CGFloat, label: CGFloat) -> Int {
    let minimum = max(48, ceil(label) + 4)
    return width >= 4 * minimum ? 4 : width >= 2 * minimum ? 2 : 1
  }

  init(_ size: CGSize) {
    let content = max(0, size.width - 36)
    wide = content >= 560 && size.width > size.height
    let width = wide ? (content - 12) / 2 : content
    cover = CGSize(width: width, height: min(width * 9 / 16, size.height / 2))
  }

  static func validName(_ value: String) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && value.unicodeScalars.count <= 64
      && !value.unicodeScalars.contains { $0.properties.generalCategory == .control }
  }
}

enum Tool: String, CaseIterable, Identifiable {
  case files, view, terminal, tunnel, restart, shutdown
  var id: String { rawValue }
  static func order(_ value: String) -> [Tool] {
    var result = [Tool]()
    for t in value.split(separator: ",").compactMap({ Tool(rawValue: String($0)) }) + allCases
    where !result.contains(t) { result.append(t) }
    return result
  }
  static func move(_ item: Tool, to index: Int, in draft: inout [Tool]) -> Bool {
    guard let old = draft.firstIndex(of: item), draft.indices.contains(index), index != old else {
      return false
    }
    draft.remove(at: old)
    draft.insert(item, at: index)
    return true
  }
  // Escape closes the picker first, then discards the draft, then leaves More Tools.
  static func cancelEdit(moving: inout Tool?, draft: inout [Tool]) -> Bool {
    if moving != nil {
      moving = nil
      return true
    }
    guard !draft.isEmpty else { return false }
    draft = []
    return true
  }
  static func position(_ index: Int) -> String {
    "第 \(index+1) 位 · " + (index < 3 ? "设备详情" : "更多工具")
  }
}
