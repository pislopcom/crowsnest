import Foundation

/// A pane in the Rex terminal multiplexer. Rex puts its ID in the environment of everything it starts.
struct RexPane {
    var block: String, server: String?

    init?(pid: pid_t) {
        let env = RexPane.environment(pid, ["REX_BLOCK", "REX_SERVER"])
        guard let b = env["REX_BLOCK"], b.range(of: "^block:[0-9a-f-]+$", options: .regularExpression) != nil else { return nil }
        block = b; server = env["REX_SERVER"]
    }

    /// Reads only the named variables. Works for the user's own processes.
    private static func environment(_ pid: pid_t, _ names: Set<String>) -> [String: String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [:] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [:] }
        // The argument count, the program's path, padding, the arguments, then the environment
        var skip = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }
        while i < size, buf[i] == 0 { i += 1 }
        var out: [String: String] = [:]
        while i < size {
            let end = buf[i..<size].firstIndex(of: 0) ?? size
            if skip > 0 { skip -= 1 }
            else if end == i { break }
            else if let eq = buf[i..<end].firstIndex(of: UInt8(ascii: "=")) {
                let name = String(decoding: buf[i..<eq], as: UTF8.self)
                if names.contains(name) { out[name] = String(decoding: buf[(eq + 1)..<end], as: UTF8.self) }
            }
            i = end + 1
        }
        return out
    }

    /// Shows the pane in the Rex app. Returns what went wrong, if anything.
    func show() -> String? {
        // A pane keeps its ID when it moves, so look up where it is now.
        let found = Rex.run(["block", "inspect", "-s", block, block, "--json"], server)
        guard found.ok else { return Shell.find("rex") == nil ? Rex.missing : "That pane is no longer open in Rex." }
        let info = Rex.json(found.out), b = info["block"] as? [String: Any] ?? [:]
        guard let session = info["session_id"] as? String, let window = b["window_id"] as? String else { return Rex.confusing }
        return Rex.show(session: session, window: window, block: block, server)
    }
}

/// Runs Rex's command line tool. A nil server is the one on this Mac.
enum Rex {
    static let missing = "Rex’s command line tool is not installed."
    static let confusing = "Rex gave an answer Crowsnest doesn’t understand."

    static func run(_ a: [String], _ server: String? = nil) -> (ok: Bool, out: String, err: String) {
        Shell.run("rex", (server.map { ["-S", $0] } ?? []) + a)
    }
    static func json(_ s: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:] }

    /// The Rex app on this Mac, not one connected from another device
    private static func app(_ server: String?) -> String? {
        let clients = json(run(["client", "ls", "--json"], server).out)["clients"] as? [[String: Any]] ?? []
        return clients.first {
            ($0["info"] as? [String: Any])?["kind"] as? String == "app" && ($0["principal"] as? [String: Any])?["transport"] as? String == "unix"
        }?["client_id"] as? String
    }

    /// If this fails, it leaves Rex where it is, so that it doesn’t cover the message.
    static func show(session: String, window: String, block: String, _ server: String? = nil) -> String? {
        let focus = run(["focus", "-s", session, block], server)
        guard focus.ok else { return focus.err }
        guard let app = Rex.app(server) else { return "The Rex app isn’t connected. Open it, then try again." }
        let select = run(["-C", app, "do", "session.select", "session_id=\(session)", "window_id=\(window)"], server)
        if select.ok { return openApp() }
        return select.err.contains("Remote Control")
            ? "To let Crowsnest switch to the right session, turn on Remote Control in Rex’s Settings, under General."
            : select.err
    }

    static func openApp() -> String? {
        let r = Shell.run("/usr/bin/open", ["-b", "com.superlogical.rex"])
        return r.ok ? nil : r.err
    }

    /// Shows a terminal that is already in the folder, or else starts a session there. An empty shell is the login shell.
    /// With `inside`, a terminal in a folder within it will do.
    static func open(folder: String, inside: Bool, shell: String) -> String? {
        guard Shell.find("rex") != nil else { return missing }
        guard FileManager.default.fileExists(atPath: folder) else { return "That folder is gone." }
        guard app(nil) != nil else { return "The Rex app isn’t connected. Open it, then try again." }
        if let t = terminal(in: folder, inside: inside) { return show(session: t.session, window: t.window, block: t.block) }
        guard shell.isEmpty || FileManager.default.isExecutableFile(atPath: shell) else { return "\(shell) is not installed. Choose another shell." }
        let new = run(["new", (folder as NSString).lastPathComponent, "--cwd", folder, "--json"]
                      + (shell.isEmpty ? [] : ["--shell=none", "--", shell, "-l"]))
        guard new.ok else { return new.err }
        let info = json(new.out), w = (info["initial_windows"] as? [[String: Any]])?.first ?? [:]
        guard let session = info["session_id"] as? String, let window = w["window_id"] as? String,
              let block = (w["block_ids"] as? [String])?.first else { return confusing }
        return show(session: session, window: window, block: block)
    }

    private typealias Terminal = (session: String, window: String, block: String)
    private static func terminal(in folder: String, inside: Bool) -> Terminal? {
        let sessions = json(run(["ls", "--json"]).out)["sessions"] as? [[String: Any]] ?? []
        var all: [Terminal] = []
        // The quick terminal is a panel of its own, not a session to switch to.
        for s in sessions where s["label"] as? String != "quick-terminal" {
            guard let id = s["session_id"] as? String else { continue }
            for b in json(run(["block", "ls", "-s", id, "--json"]).out)["blocks"] as? [[String: Any]] ?? []
            where b["creator_name"] as? String == "com.superlogical.terminal" {
                if let block = b["block_id"] as? String, let window = b["window_id"] as? String { all.append((id, window, block)) }
            }
        }
        var at = [String?](repeating: nil, count: all.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: all.count) { i in
            func ask(_ method: String) -> [String: Any] {
                json(run(["do", "com.superlogical.terminal.\(method)", "-s", all[i].session, "-b", all[i].block, "--json"]).out)
            }
            // Not every shell tells Rex its folder: fish does, zsh doesn't. Then ask where the running program is.
            let path = (ask("pwd")["pwd"] as? String).flatMap { $0.hasPrefix("/") ? $0 : URL(string: $0)?.path }
                ?? (ask("process")["foreground"] as? [String: Any])?["cwd"] as? String
            lock.lock(); at[i] = path; lock.unlock()
        }
        // The folder itself first, then one inside it
        return (at.firstIndex { $0 == folder } ?? at.firstIndex { inside && $0?.hasPrefix(folder + "/") == true }).map { all[$0] }
    }
}
