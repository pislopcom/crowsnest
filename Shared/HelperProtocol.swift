import Foundation
import IOKit

/// The complete set of things the root helper will do. It takes no other input.
enum HelperCommand: String { case awake, normal, status }

enum HelperReply: String { case awake, normal, error, alreadyDisabled }

func leaseRefusal(marked: Bool, disabled: Bool?) -> HelperReply? {
    guard !marked, let disabled else { return .error }
    return disabled ? .alreadyDisabled : nil
}

func powerFlag(_ key: String) -> Bool? {
    let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard s != 0 else { return nil }
    defer { IOObjectRelease(s) }
    // Missing until it is first set, so that is the same as off.
    guard let value = IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else { return false }
    return value as? Bool
}

enum HelperPaths {
    static let label = "com.pislop.crowsnest.helper"
    static let socket = "/var/run/com.pislop.crowsnest.helper.sock"
    static let state = "/Library/Application Support/Crowsnest/awake"
}

/// The app has to repeat `awake` within this time, or normal sleep returns.
let leaseSeconds = 180.0

func unixAddress(_ path: String) -> sockaddr_un {
    var a = sockaddr_un()
    a.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &a.sun_path) { buf in buf.copyBytes(from: path.utf8.prefix(buf.count - 1)) }
    return a
}
func withSockaddr<T>(_ a: inout sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
}
func setTimeouts(_ fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    let size = socklen_t(MemoryLayout<timeval>.size)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, size)
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
}
