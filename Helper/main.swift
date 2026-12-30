// Root daemon that lets the Mac stay awake with its lid closed (`pmset disablesleep`).
// Accepts awake / normal / status on a Unix socket, from one user only. `awake` is a lease: if the app
// stops renewing it, because it crashed or was killed, normal sleep returns within three minutes.
// Usage: crowsnest-helper --uid <uid>
import Foundation

func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

guard getuid() == 0 else { log("must run as root"); exit(1) }
guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--uid",
      let allowedUID = uid_t(CommandLine.arguments[2]), allowedUID != 0 else { log("usage: --uid <uid>"); exit(1) }

/// Counts during sleep too.
@Sendable func clock() -> Double {
    var t = timespec()
    clock_gettime(CLOCK_MONOTONIC, &t)
    return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
}

@Sendable func pmset(_ on: Bool) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    p.arguments = ["-a", "disablesleep", on ? "1" : "0"]
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { return false }
    // The setting can arrive a moment after pmset is done.
    for _ in 0..<15 {
        if powerFlag("SleepDisabled") == on { return true }
        usleep(100_000)
    }
    return false
}

/// All state below is only touched on this queue.
let queue = DispatchQueue(label: "state")
var leaseEnds: Double?
let fm = FileManager.default

// The marker outlives a crash or a power cut, so sleep is restored at the next start. Without it the
// setting was made by someone else and is left alone.
var marked: Bool { fm.fileExists(atPath: HelperPaths.state) }

@Sendable func begin() -> HelperReply {
    if leaseEnds == nil {
        if let refusal = leaseRefusal(marked: marked, disabled: powerFlag("SleepDisabled")) { return refusal }
        try? fm.createDirectory(atPath: (HelperPaths.state as NSString).deletingLastPathComponent,
                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        guard fm.createFile(atPath: HelperPaths.state, contents: Data()), pmset(true) else { return .error }
    }
    leaseEnds = clock() + leaseSeconds
    return .awake
}
@Sendable func end() -> Bool {
    leaseEnds = nil
    guard marked else { return true }
    guard pmset(false) else { return false }
    do { try fm.removeItem(atPath: HelperPaths.state); return true }
    catch { log("Could not remove sleep marker: \(error)"); return false }
}
func handle(_ c: HelperCommand) -> HelperReply {
    switch c {
    case .awake: return begin()
    case .normal: return end() ? .normal : .error
    case .status: return leaseEnds != nil ? .awake : marked ? .error : .normal
    }
}

queue.sync { _ = end() }
let timer = DispatchSource.makeTimerSource(queue: queue)
timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
timer.setEventHandler {
    if let t = leaseEnds {
        guard clock() > t else { return }
        log("lease ran out")
    } else if !marked { return }
    _ = end()
}
timer.resume()

var signalSources: [DispatchSourceSignal] = []
for s in [SIGTERM, SIGINT] {
    signal(s, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: s, queue: queue)
    source.setEventHandler { _ = end(); unlink(HelperPaths.socket); exit(0) }
    source.resume()
    signalSources.append(source)
}

unlink(HelperPaths.socket)
let server = socket(AF_UNIX, SOCK_STREAM, 0)
var address = unixAddress(HelperPaths.socket)
umask(0o177)
guard server >= 0, withSockaddr(&address, { bind(server, $0, $1) }) == 0,
      chown(HelperPaths.socket, allowedUID, 0) == 0, listen(server, 8) == 0 else {
    log("socket setup failed: \(String(cString: strerror(errno)))"); exit(1)
}
umask(0o022)

Thread.detachNewThread {
    while true {
        let client = accept(server, nil, nil)
        if client < 0 { usleep(100_000); continue }
        defer { close(client) }
        setTimeouts(client, seconds: 2)
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == allowedUID else { continue }
        var buf = [UInt8](repeating: 0, count: 32)
        let n = read(client, &buf, buf.count)
        guard n > 0 else { continue }
        let text = String(decoding: buf.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let reply = HelperCommand(rawValue: text).map { c in queue.sync { handle(c).rawValue } } ?? "error"
        _ = (reply + "\n").withCString { write(client, $0, strlen($0)) }
    }
}
dispatchMain()
