import AppKit

struct AppUsage: Identifiable {
    var id: String { name }
    var name: String
    var rate: Rate
}

/// Traffic of one app over one interface.
struct AppLink: Hashable { var device: String, app: String }

/// What each app sent and received between two `nettop` samples. Use from one queue only.
/// A sample costs about 0.07 s of processor time. Leaving nettop running costs far more: it never rests.
final class AppSampler {
    typealias Sockets = [String: [String: Counters]]       // "process.pid\tsocket" -> interface -> bytes since it opened
    private var last: Sockets?
    private var lastTime = 0.0
    private var names: [String: String] = [:]

    func reset() { last = nil; names = [:] }

    /// nil until there are two samples to compare.
    func sample() -> (seconds: Double, used: [AppLink: Counters])? {
        let cur = AppSampler.parse(Network.run("/usr/bin/nettop", ["-L", "1", "-x", "-n", "-J", "interface,state,bytes_in,bytes_out"]))
        guard !cur.isEmpty else { return nil }
        let t = now(), dt = max(t - lastTime, 0.1)
        defer { last = cur; lastTime = t }
        guard let last else { return nil }
        var out: [AppLink: Counters] = [:], seen: [String: String] = [:]
        for (process, device, c) in AppSampler.difference(cur, last) {
            let app = names[process] ?? AppSampler.name(process)
            seen[process] = app
            out[AppLink(device: device, app: app), default: Counters()].add(c)
        }
        names = seen
        return (dt, out)
    }

    /// A line per process, followed by a line per connection. The figures are counted from the end, as names can hold commas.
    static func parse(_ csv: String) -> Sockets {
        var out: Sockets = [:], process = ""
        for line in csv.split(separator: "\n") {
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count >= 6 else { continue }
            let name = f[0..<(f.count - 5)].joined(separator: ",")
            guard name.contains("<->") else { process = name; continue }
            guard let rx = UInt64(f[f.count - 3]), let tx = UInt64(f[f.count - 2]) else { continue }
            out[process + "\t" + name, default: [:]][String(f[f.count - 5]), default: Counters()].add(Counters(rx: rx, tx: tx))
        }
        return out
    }

    /// Loopback never leaves the Mac, so it is left out.
    static func difference(_ cur: Sockets, _ last: Sockets) -> [(process: String, device: String, bytes: Counters)] {
        var out: [(process: String, device: String, bytes: Counters)] = []
        for (socket, devices) in cur {
            let before = last[socket] ?? [:]
            for (device, c) in devices where !device.hasPrefix("lo") {
                // A socket can move to another interface and keep its count. A new one starts from zero.
                let moved = before.filter { devices[$0.key] == nil }.values.max { $0.rx < $1.rx }
                let old = before[device] ?? moved ?? Counters()
                let d = Counters(rx: c.rx > old.rx ? c.rx - old.rx : 0, tx: c.tx > old.tx ? c.tx - old.tx : 0)
                if d.rx + d.tx > 0 { out.append((String(socket.prefix { $0 != "\t" }), device, d)) }
            }
        }
        return out
    }

    /// Turns "Brave Browser H.23823" into the app that owns the process.
    private static func name(_ process: String) -> String {
        guard let dot = process.lastIndex(of: "."), let pid = pid_t(process[process.index(after: dot)...]) else { return process }
        return programName(pid, String(process[..<dot]))
    }
}

/// Icons by app name. Main thread only.
enum AppIcons {
    private static var known: [String: NSImage?] = [:]
    static func icon(_ app: String) -> NSImage? {
        if Sample.enabled { return nil }
        if let i = known[app] { return i }
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleURL).first { $0.deletingPathExtension().lastPathComponent == app }?.path
        let path = running ?? ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"].map { "\($0)/\(app).app" }
            .first { FileManager.default.fileExists(atPath: $0) }
        let icon = path.map { NSWorkspace.shared.icon(forFile: $0) }
        known[app] = .some(icon)
        return icon
    }
}
