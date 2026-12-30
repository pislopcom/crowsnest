import Foundation

struct Listener: Identifiable {
    var id: String { "\(pid):\(port)" }
    var pid: pid_t, port: Int
    var name: String, path: String
    var folder: String            // where the program was started
    var open: Bool                // reachable from other devices, unless a firewall blocks it
    var isColima: Bool
}

final class PortsModel: Tool {
    @Published var list: [Listener] = []

    override func refresh() { load(PortsModel.read) { self.list = $0 } }

    static func read() -> [Listener] {
        // One letter per field: p = process, c = command, n = address
        let out = Shell.run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"]).out
        var pid: pid_t = 0, name = "", found: [String: Listener] = [:]
        for l in out.split(separator: "\n") {
            let v = String(l.dropFirst())
            switch l.first {
            case "p": pid = pid_t(v) ?? 0
            case "c": name = v
            case "n":
                guard let i = v.lastIndex(of: ":"), let port = Int(v[v.index(after: i)...]) else { continue }
                let host = v[..<i], local = host.hasPrefix("127.") || host == "[::1]" || host == "localhost"
                let key = "\(pid):\(port)"
                if found[key] != nil { if !local { found[key]!.open = true } }
                else {
                    let path = processPath(pid)
                    found[key] = Listener(pid: pid, port: port, name: appName(path) ?? name, path: path, folder: "", open: !local, isColima: false)
                }
            default: break
            }
        }
        let pids = Set(found.values.map { String($0.pid) }).joined(separator: ",")
        if pids.isEmpty { return [] }
        var folder: [pid_t: String] = [:], colima = Set<pid_t>()
        for l in Shell.run("/usr/sbin/lsof", ["-a", "-d", "cwd", "-p", pids, "-Fpn"]).out.split(separator: "\n") {
            if l.first == "p" { pid = pid_t(l.dropFirst()) ?? 0 } else if l.first == "n" { folder[pid] = String(l.dropFirst()) }
        }
        for l in Shell.run("/bin/ps", ["-ww", "-o", "pid=,command=", "-p", pids]).out.split(separator: "\n") where l.contains("/.colima/") {
            if let p = l.split(separator: " ").first.flatMap({ pid_t($0) }) { colima.insert(p) }
        }
        return found.values.map {
            var x = $0
            x.folder = folder[x.pid] ?? ""; x.isColima = colima.contains(x.pid)
            return x
        }.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
    }

    func stop(_ l: Listener) {
        act {
            // The number may belong to another program by now.
            guard processPath(l.pid) == l.path, PortsModel.read().contains(where: { $0.id == l.id }) else { return "\(l.name) had already stopped." }
            guard kill(l.pid, SIGTERM) == 0 else { return "Couldn’t stop \(l.name): \(String(cString: strerror(errno)))." }
            for _ in 0..<20 { if kill(l.pid, 0) != 0 { return nil }; usleep(100_000) }
            return "\(l.name) was asked to stop but is still running."
        }
    }
}
