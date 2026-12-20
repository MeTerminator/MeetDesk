import CryptoKit
import UIKit

@MainActor protocol TextPasteboard: AnyObject {
  var changeCount: Int { get }
  var string: String? { get set }
}
extension UIPasteboard: TextPasteboard {}

@MainActor final class ClipboardSync {
  private let source: (any TextPasteboard)?
  private var board: any TextPasteboard { source ?? UIPasteboard.general }
  private var previous: SHA256.Digest?
  private var changeCount = 0
  private(set) var generation: UInt64 = 0

  init(source: (any TextPasteboard)? = nil) { self.source = source }

  func reset(active: Bool) {
    generation &+= 1
    previous = nil
    // Never forward a copy made before opt-in or while the desktop was inactive.
    if active { changeCount = board.changeCount }
  }

  func localChange() -> Hbb_Clipboard? {
    guard board.changeCount != changeCount else { return nil }
    changeCount = board.changeCount
    // Match Android String.length(), including surrogate pairs.
    guard let text = board.string, text.utf16.count <= 1_048_576 else { return nil }
    let bytes = Data(text.utf8)
    let digest = SHA256.hash(data: bytes)
    guard previous != digest else { return nil }
    previous = digest
    return .with {
      $0.content = bytes
      $0.format = .text
    }
  }

  func receive(_ clip: Hbb_Clipboard) {
    guard clip.format == .text, let bytes = try? unpack(clip.content, clip.compress),
      let text = String(data: bytes, encoding: .utf8)
    else { return }
    let digest = SHA256.hash(data: bytes)
    guard previous != digest else { return }
    previous = digest
    board.string = text
    changeCount = board.changeCount
  }
}

extension Session {
  var canSyncClipboard: Bool {
    wireless == nil && clipboard && ready && acceptsInput
  }

  func toggleClipboard() {
    guard canConfigureClipboard else { return }
    clipboard.toggle()
    clipSync.reset(active: canSyncClipboard)
    // The permission handler restores the host subscription only if still opted in.
    if inputAllowed { post(.with { $0.misc.option.disableClipboard = clipboard ? .no : .yes }) }
  }

  func pasteChanged() {
    guard canSyncClipboard, let clip = clipSync.localChange() else { return }
    post(.with { $0.clipboard = clip })
  }
}
