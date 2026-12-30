import Foundation

struct Agent: Identifiable {
    var id: String, tool: String, name: String, folder: String
    var busy: Bool
    var command = false     // its turn is over, but a command it started is still running
    var since: Date
    var pane: RexPane?          // nil outside Rex, and for Codex, whose sessions don't name their process
    var isOpen: Bool { tool == "Claude" }     // Codex doesn't say
}

/// Claude Code notes the state of each open session in ~/.claude/sessions. Codex keeps a log per
/// session, which says when a turn starts and ends but not whether its window is still open.
final class AgentsModel: Tool {
    @Published var list: [Agent] = []
    @Published var notify = Sample.defaults?.bool(forKey: "notifyAgents") ?? false {
        didSet {
            UserDefaults.standard.set(notify, forKey: "notifyAgents")
            if notify { Notify.ask { self.message = $0 } }
        }
    }
    var busy: Int { list.filter(\.busy).count }
    var waiting: Int { list.filter { $0.isOpen && !$0.busy && !$0.command }.count }

    override func refresh() {
        load({ AgentsModel.claude() + AgentsModel.codex() }) { new in
            if self.notify {
                for a in new where !a.busy && self.list.contains(where: { $0.id == a.id && $0.busy }) { self.tell(a) }
            }
            self.list = new.sorted { ($0.busy ? 0 : 1, $1.since) < ($1.busy ? 0 : 1, $0.since) }
        }
    }

    func show(_ p: RexPane) { rex { p.show() } }

    private func tell(_ a: Agent) {
        Notify.send(Notice(id: a.id, title: "\(a.tool) is ready for you", body: a.name, page: .agents))
    }

    static func claude() -> [Agent] {
        struct S: Decodable { var pid: pid_t; var sessionId: String; var cwd: String; var name, status: String?; var updatedAt, statusUpdatedAt: Double? }
        let dir = NSHomeDirectory() + "/.claude/sessions"
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }.compactMap { f in
            guard let d = FileManager.default.contents(atPath: "\(dir)/\(f)"), let s = try? JSONDecoder().decode(S.self, from: d),
                  !LimitsModel.isOwn(s.pid), kill(s.pid, 0) == 0 else { return nil }
            return Agent(id: s.sessionId, tool: "Claude", name: s.name ?? (s.cwd as NSString).lastPathComponent, folder: s.cwd,
                         busy: s.status == "busy", command: s.status == "shell", since: Date(timeIntervalSince1970: (s.statusUpdatedAt ?? s.updatedAt ?? 0) / 1000),
                         pane: RexPane(pid: s.pid))
        }
    }

    /// Sessions used in the last 12 hours.
    static func codex() -> [Agent] {
        let fm = FileManager.default, root = NSHomeDirectory() + "/.codex/sessions"
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy/MM/dd"
        var out: [Agent] = []
        for back in 0..<7 {      // files stay in the folder of the day the session began
            let dir = "\(root)/\(day.string(from: Date().addingTimeInterval(Double(-back) * 86400)))"
            for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".jsonl") {
                let path = "\(dir)/\(f)"
                guard let m = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date, m.timeIntervalSinceNow > -12 * 3600,
                      let h = FileHandle(forReadingAtPath: path) else { continue }
                defer { try? h.close() }
                let head = String(decoding: (try? h.read(upToCount: 64 * 1024)) ?? Data(), as: UTF8.self)
                let size = (try? h.seekToEnd()) ?? 0
                try? h.seek(toOffset: size > 256 * 1024 ? size - 256 * 1024 : 0)
                let tail = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
                let started = tail.range(of: "\"type\":\"task_started\"", options: .backwards)?.lowerBound
                let ended = ["task_complete", "turn_aborted"].compactMap { tail.range(of: "\"type\":\"\($0)\"", options: .backwards)?.lowerBound }.max()
                // A turn that has been silent for 10 minutes was probably closed.
                let busy = m.timeIntervalSinceNow > -600 && (started.map { s in ended.map { s > $0 } ?? true } ?? (ended == nil))
                var cwd = ""
                if let r = head.range(of: "\"cwd\":\"") { cwd = String(head[r.upperBound...].prefix { $0 != "\"" }).replacingOccurrences(of: "\\/", with: "/") }
                out.append(Agent(id: f, tool: "Codex", name: cwd.isEmpty ? "Session" : (cwd as NSString).lastPathComponent, folder: cwd, busy: busy, since: m))
            }
        }
        return out
    }
}
