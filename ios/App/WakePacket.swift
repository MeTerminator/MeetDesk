import Darwin
import Foundation
import Network

enum WakePacket {
  static var broadcastEnabled: Bool {
    #if MEETDESK_MULTICAST
      true
    #else
      false
    #endif
  }
  static func magic(_ mac: Data) throws -> Data {
    guard mac.count == 6, let first = mac.first, first & 1 == 0, mac.contains(where: { $0 != 0 })
    else { throw Failure("MAC 地址无效") }
    var packet = Data(repeating: 255, count: 6)
    for _ in 0..<16 { packet.append(mac) }
    return packet
  }
  static func broadcastAddress(_ ip: UInt32, mask: UInt32) -> UInt32? {
    guard mask != 0, ~mask > 1, (~mask & (~mask &+ 1)) == 0 else { return nil }
    return ip | ~mask
  }
  static func destinations() -> Set<UInt32> {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let first else { return [] }
    defer { freeifaddrs(first) }
    var result = Set<UInt32>()
    var next: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = next {
      let item = entry.pointee
      next = item.ifa_next
      let flags = Int32(bitPattern: item.ifa_flags)
      guard flags & IFF_UP != 0, flags & IFF_BROADCAST != 0, flags & IFF_LOOPBACK == 0,
        let ip = item.ifa_addr, ip.pointee.sa_family == AF_INET, let mask = item.ifa_netmask
      else { continue }
      let addr = ip.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        $0.pointee.sin_addr.s_addr.bigEndian
      }
      let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        $0.pointee.sin_addr.s_addr.bigEndian
      }
      if let destination = broadcastAddress(addr, mask: bits) { result.insert(destination) }
    }
    return result
  }
  static func broadcast(_ mac: Data) throws {
    guard broadcastEnabled else { throw Failure("当前签名不支持本机广播，请选择代发设备或填写目标地址") }
    let packet = try magic(mac)
    let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard socket >= 0 else { throw Failure("无法创建唤醒连接") }
    defer { Darwin.close(socket) }
    var yes: Int32 = 1
    guard
      setsockopt(socket, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
    else { throw Failure("无法启用局域网广播") }
    var targets = destinations()
    if targets.isEmpty { targets.insert(UInt32.max) }
    var delivered = false
    for ip in targets {
      var dest = sockaddr_in()
      dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      dest.sin_family = sa_family_t(AF_INET)
      dest.sin_port = UInt16(9).bigEndian
      dest.sin_addr.s_addr = ip.bigEndian
      let count = withUnsafePointer(to: &dest) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
          packet.withUnsafeBytes { raw in
            Darwin.sendto(
              socket, raw.baseAddress, raw.count, 0, addr, socklen_t(MemoryLayout<sockaddr_in>.size)
            )
          }
        }
      }
      if count == packet.count { delivered = true }
    }
    guard delivered else { throw Failure("无法发送局域网广播，请检查本地网络权限或使用代发设备") }
  }
}
