import Foundation
import SystemConfiguration

struct NetworkInterfaceInfo: Identifiable, Equatable {
  let id: String
  let name: String
  let ip: String
  let netmask: String
  let isLinkLocal: Bool
  let isDefault: Bool
  let displayName: String

  var label: String { "\(ip) (\(displayName))" }
  var hostPort: String { "" }

  static func == (l: NetworkInterfaceInfo, r: NetworkInterfaceInfo) -> Bool {
    l.id == r.id && l.ip == r.ip
  }
}

enum NetworkInterfaces {

  static func allIPv4() -> [NetworkInterfaceInfo] {
    let defaultIf = defaultInterfaceName()
    var result: [NetworkInterfaceInfo] = []
    var seen = Set<String>()

    var addrsPtr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&addrsPtr) == 0, let first = addrsPtr else { return [] }
    defer { freeifaddrs(first) }

    var cur: UnsafeMutablePointer<ifaddrs>? = first
    while let ifa = cur {
      defer { cur = ifa.pointee.ifa_next }
      guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
      let name = String(cString: ifa.pointee.ifa_name)
      if shouldSkip(name) { continue }

      let ip = ipString(sa)
      let mask = ifa.pointee.ifa_netmask.flatMap { ipString($0) } ?? "255.255.255.0"
      let key = "\(name)_\(ip)"
      guard !seen.contains(key) else { continue }
      seen.insert(key)

      let linkLocal = ip.hasPrefix("169.254.")
      let info = NetworkInterfaceInfo(
        id: key, name: name, ip: ip, netmask: mask,
        isLinkLocal: linkLocal,
        isDefault: name == defaultIf,
        displayName: humanName(name)
      )
      result.append(info)
    }

    result.sort { a, b in
      if a.isDefault != b.isDefault { return a.isDefault }
      if a.isLinkLocal != b.isLinkLocal { return !a.isLinkLocal }
      return a.name < b.name
    }
    return result
  }

  static func bestIP(for senderIP: String, interfaces: [NetworkInterfaceInfo]) -> String? {
    // Priority 1: ALWAYS prefer link-local if available (USB has lowest latency)
    if let linkLocal = interfaces.first(where: { $0.isLinkLocal }) {
      return linkLocal.ip
    }

    // Priority 2: same subnet (typically Wi-Fi or Ethernet)
    for iface in interfaces {
      if sameSubnet(senderIP, iface.ip, iface.netmask) { return iface.ip }
    }

    // Priority 3: any non-link-local interface
    return interfaces.first(where: { !$0.isLinkLocal })?.ip
  }

  static func sameSubnet(_ a: String, _ b: String, _ mask: String) -> Bool {
    guard let ia = inet_addr32(a), let ib = inet_addr32(b), let im = inet_addr32(mask) else {
      return false
    }
    return (ia & im) == (ib & im)
  }

  private static func inet_addr32(_ s: String) -> UInt32? {
    var addr = in_addr()
    guard inet_pton(AF_INET, s, &addr) == 1 else { return nil }
    return addr.s_addr
  }

  private static func ipString(_ sa: UnsafeMutablePointer<sockaddr>) -> String {
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
      var addr = sin.pointee.sin_addr
      inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
    }
    return String(cString: buf)
  }

  private static func shouldSkip(_ name: String) -> Bool {
    let skip = ["lo", "utun", "vmnet", "awdl", "llw", "anpi", "gif", "stf", "ap", "ipsec", "pktap"]
    return skip.contains(where: { name.hasPrefix($0) })
  }

  private static func humanName(_ name: String) -> String {
    if let scName = scDisplayName(name) { return scName }
    if name == "en0" { return "Wi-Fi" }
    if name == "en1" { return "Ethernet" }
    if name.hasPrefix("en") { return "Ethernet (\(name))" }
    if name.hasPrefix("bridge") { return "Bridge (\(name))" }
    return name
  }

  private static func scDisplayName(_ bsd: String) -> String? {
    guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return nil }
    for iface in all {
      if let b = SCNetworkInterfaceGetBSDName(iface) as String?, b == bsd {
        return SCNetworkInterfaceGetLocalizedDisplayName(iface) as String?
      }
    }
    return nil
  }

  static func defaultInterfaceName() -> String? {
    var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_GATEWAY]
    var len: size_t = 0
    guard sysctl(&mib, u_int(mib.count), nil, &len, nil, 0) == 0, len > 0 else { return nil }
    var buffer = [UInt8](repeating: 0, count: len)
    guard sysctl(&mib, u_int(mib.count), &buffer, &len, nil, 0) == 0, len > 0 else { return nil }

    // The whole walk stays inside one withUnsafeBytes. The previous version
    // called it per iteration and returned the pointer out of the closure -
    // that pointer is only valid for the closure's duration, so every
    // dereference afterwards was undefined behaviour.
    let byteCount = min(len, buffer.count)
    return buffer.withUnsafeBytes { raw -> String? in
      guard let base = raw.baseAddress else { return nil }
      let header = MemoryLayout<rt_msghdr>.size
      var offset = 0

      while offset + header <= byteCount {
        let msg = base.advanced(by: offset).assumingMemoryBound(to: rt_msghdr.self)
        let msgLen = Int(msg.pointee.rtm_msglen)
        // A zero or negative length would spin here forever, and one running
        // past the buffer would read out of bounds.
        guard msgLen >= header, offset + msgLen <= byteCount else { return nil }

        if msg.pointee.rtm_addrs & RTA_DST != 0,
          offset + header + MemoryLayout<sockaddr_in>.size <= byteCount
        {
          let sock = base.advanced(by: offset + header).assumingMemoryBound(to: sockaddr.self)
          if sock.pointee.sa_family == AF_INET {
            let sin = UnsafeRawPointer(sock).assumingMemoryBound(to: sockaddr_in.self)
            if sin.pointee.sin_addr.s_addr == 0 {
              var nameBuf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
              if let ptr = if_indextoname(UInt32(msg.pointee.rtm_index), &nameBuf) {
                return String(cString: ptr)
              }
            }
          }
        }
        offset += msgLen
      }
      return nil
    }
  }
}
