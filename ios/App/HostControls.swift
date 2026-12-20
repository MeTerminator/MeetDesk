import Foundation

/// Host-reported capabilities and resources leased to this control session.
struct HostControls {
  private(set) var muted: Bool?
  private(set) var virtual = false
  private(set) var extended = false
  private(set) var curtain = false
  private(set) var privacy = false
  private(set) var owned = [String: Int32]()
  var notice = ""
  var error = ""

  init(_ additions: String = "") {
    guard
      let extra = try? JSONSerialization.jsonObject(with: Data(additions.utf8)) as? [String: Any]
    else { return }
    muted = extra["meetdesk_host_mute"] as? Bool
    virtual = extra["meetdesk_native_displays"] as? Bool ?? false
    extended = extra["meetdesk_extra_active"] as? Bool ?? false
    curtain = extra["meetdesk_privacy_curtain"] as? Bool ?? false
    privacy = extra["meetdesk_super_active"] as? Bool ?? false
    owned = extra["meetdesk_owned_displays"] as? [String: Int32] ?? [:]
  }

  func selectedKey(_ displays: [Hbb_DisplayInfo], index: Int) -> Int32? {
    guard virtual, displays.indices.contains(index), let key = owned[displays[index].name],
      key > 0, key <= Int32.max - 2
    else { return nil }
    return key
  }

  mutating func receive(_ type: String, title: String, text: String) -> Bool {
    switch type {
    case "meetdesk-virtual-display-error":
      error = text.isEmpty ? "显示器设置失败" : text
    case "meetdesk-super-on", "meetdesk-super-off":
      privacy = type == "meetdesk-super-on"
      notice = text
    case "meetdesk-display-updated":
      owned = (try? JSONDecoder().decode([String: Int32].self, from: Data(title.utf8))) ?? [:]
      extended = true
      notice = text
    case "meetdesk-displays-removed":
      owned.removeAll()
      extended = false
      notice = text
    case "meetdesk-mute-updated", "meetdesk-mute-error":
      muted = title.lowercased() == "true"
      if type == "meetdesk-mute-error" {
        error = text.isEmpty ? "无法更改被控端声音" : text
      } else {
        notice = muted == true ? "被控端已静音" : "已结束本次会话的被控端静音"
      }
    default: return false
    }
    return true
  }
}
