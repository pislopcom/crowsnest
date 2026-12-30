import Foundation
import SystemConfiguration

struct Counters: Equatable {
    var rx: UInt64 = 0, tx: UInt64 = 0
    var sum: UInt64 { rx + tx }
    mutating func add(_ c: Counters) { rx += c.rx; tx += c.tx }
}
struct Rate { var down: Double = 0, up: Double = 0 }

enum LinkState { case defaultRoute, active, idle, disconnected }

struct Link: Identifiable {
    var id: String
    var name: String          // "Wi-Fi", or the interface name when macOS has no label for it
    var device: String?       // nil for a VPN that is configured but not connected
    var v4: [String] = []
    var v6: [String] = []     // routable addresses only; fe80:: is left out
    var isUp = false
    var isTunnel = false
    var state: LinkState = .idle
    var status: String?       // replaces the state's label
    var detail: String?
    var rate = Rate()
}

enum Network {
    /// Hardware links. VPN traffic also crosses these, so tunnels must not be added on top.
    static func isPhysical(_ n: String) -> Bool { n.hasPrefix("en") || n.hasPrefix("pdp_ip") }
    static func isTunnel(_ n: String) -> Bool {
        ["utun", "ipsec", "ppp", "tun", "tap", "wg", "gif", "stf"].contains { n.hasPrefix($0) }
    }

    /// Byte counters for every interface, from the kernel's routing sysctl.
    static func counters() -> [String: Counters] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0 else { return [:] }
        len += 4096                                    // the list may grow between the two calls
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return [:] }
        var out: [String: Counters] = [:]
        buf.withUnsafeBytes { raw in
            var off = 0
            while off + 4 <= len {
                let size = Int(raw.loadUnaligned(fromByteOffset: off, as: UInt16.self))
                if size == 0 { break }
                if Int32(raw[off + 3]) == RTM_IFINFO2, off + MemoryLayout<if_msghdr2>.size <= len {
                    let m = raw.loadUnaligned(fromByteOffset: off, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(m.ifm_index), &name) != nil {
                        out[String(cString: name)] = Counters(rx: m.ifm_data.ifi_ibytes, tx: m.ifm_data.ifi_obytes)
                    }
                }
                off += size
            }
        }
        return out
    }

    /// Bytes since the last sample. A smaller value is a 32-bit wrap or a counter reset.
    static func delta(_ new: UInt64, _ old: UInt64) -> UInt64 {
        if new >= old { return new - old }
        let wrap: UInt64 = 1 << 32
        if old < wrap, old > wrap / 4 * 3, new < wrap / 4 { return new + wrap - old }
        return 0
    }

    private static func text(_ sa: UnsafePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
        else { return nil }
        return String(cString: host).components(separatedBy: "%")[0]
    }

    /// The local address the system would use to reach the internet.
    /// Connecting a UDP socket only does a route lookup: nothing is sent.
    private static func sourceAddress(_ family: Int32, _ target: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = family
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_flags = AI_NUMERICHOST
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(target, "53", &hints, &res) == 0, let ai = res else { return nil }
        defer { freeaddrinfo(res) }
        let fd = socket(family, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else { return nil }
        var ss = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutablePointer(to: &ss) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len) == 0 ? text($0) : nil
            }
        }
    }

    static func labels() -> [String: String] {
        var out: [String: String] = [:]
        for i in (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? [] {
            if let dev = SCNetworkInterfaceGetBSDName(i) as String?,
               let name = SCNetworkInterfaceGetLocalizedDisplayName(i) as String? { out[dev] = name }
        }
        return out
    }

    static func links() -> [Link] {
        var found: [String: Link] = [:]
        let labels = labels()
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var cur = head
        while let p = cur {
            cur = p.pointee.ifa_next
            let dev = String(cString: p.pointee.ifa_name)
            if dev.hasPrefix("lo") { continue }
            var l = found[dev] ?? Link(id: dev, name: labels[dev] ?? dev, device: dev, isTunnel: isTunnel(dev))
            let flags = Int32(bitPattern: p.pointee.ifa_flags)
            l.isUp = flags & IFF_UP != 0 && flags & IFF_RUNNING != 0
            if let sa = p.pointee.ifa_addr {
                if sa.pointee.sa_family == UInt8(AF_INET), let t = text(sa) { l.v4.append(t) }
                if sa.pointee.sa_family == UInt8(AF_INET6), let t = text(sa), !t.hasPrefix("fe80") { l.v6.append(t) }
            }
            found[dev] = l
        }
        let sources = [sourceAddress(AF_INET, "1.1.1.1"), sourceAddress(AF_INET6, "2606:4700:4700::1111")].compactMap { $0 }
        var out: [Link] = found.values.compactMap { link in
            var l = link
            let addrs = l.v4 + l.v6
            // gif0 and stf0 always exist and are never used unless configured.
            if addrs.isEmpty && (!l.isTunnel || dev(l, in: ["gif", "stf"])) { return nil }
            l.state = addrs.contains(where: sources.contains) ? .defaultRoute
                : (l.isUp && !addrs.isEmpty) ? .active : .idle
            return l
        }
        let order: [LinkState] = [.defaultRoute, .active, .idle, .disconnected]
        out.sort {
            let a = order.firstIndex(of: $0.state)!, b = order.firstIndex(of: $1.state)!
            return a != b ? a < b : $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
        return out
    }
    private static func dev(_ l: Link, in p: [String]) -> Bool { p.contains { l.id.hasPrefix($0) } }

    /// VPNs set up in System Settings that are not connected. Connected ones have an interface.
    static func disconnectedVPNs() -> [Link] {
        run("/usr/sbin/scutil", ["--nc", "list"]).split(separator: "\n").compactMap { line in
            guard line.contains("(Disconnected)") else { return nil }
            let q = line.split(separator: "\"", omittingEmptySubsequences: false)
            guard q.count >= 3 else { return nil }
            return Link(id: "vpn-\(line)", name: String(q[1]), device: nil, isTunnel: true, state: .disconnected)
        }
    }

    static func run(_ path: String, _ args: [String]) -> String {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Seconds that keep counting during sleep, so waking up does not show a false spike.
func now() -> Double {
    var t = timespec()
    clock_gettime(CLOCK_MONOTONIC, &t)
    return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
}
