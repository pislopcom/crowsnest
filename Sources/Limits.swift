import Foundation

struct PlanLimit: Identifiable, Equatable {
    var id: String { title }
    var title: String, used: Double, resets: Date?
}

struct PlanUsage: Equatable {
    var plan: String?, version: String?, limits: [PlanLimit] = [], error: String?
}

final class LimitsModel: Tool {
    @Published var claude = PlanUsage()
    @Published var codex = PlanUsage()
    @Published var updated: Date?
    @Published private(set) var busy = false
    private var sample = false

    private static func local(_ tool: String) -> String? {
        let path = NSHomeDirectory() + "/.local/bin/" + tool
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }
    private static var claudePath: String? { local("claude") ?? Shell.find("claude") }
    private static var codexPath: String? { Shell.find("codex") ?? local("codex") }
    static var hasClaude: Bool { Sample.enabled || claudePath != nil }
    static var hasCodex: Bool { Sample.enabled || codexPath != nil }

    func useSample() {
        sample = true
        let now = Sample.date
        claude = PlanUsage(plan: "Pro", version: "2.1.358", limits: [
            PlanLimit(title: "5-hour limit", used: 0.30, resets: now + 7200),
            PlanLimit(title: "Weekly · all models", used: 0.55, resets: now + 432000)])
        codex = PlanUsage(plan: "Plus", version: "0.180.0", limits: [
            PlanLimit(title: "5-hour limit", used: 0.25, resets: now + 10800),
            PlanLimit(title: "Weekly limit", used: 0.60, resets: now + 259200)])
        updated = now; loaded = true; busy = false
    }

    override func refresh() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.refresh() }; return }
        guard !sample, !reading else { return }
        busy = true
        load({
            let queue = OperationQueue()
            let a = Read(Self.readClaude), b = Read(Self.readCodex)
            queue.addOperations([a, b], waitUntilFinished: true)
            return (a.usage, b.usage)
        }) { a, b in
            guard !self.sample else { return }
            func merge(_ new: PlanUsage, _ old: PlanUsage) -> PlanUsage {
                guard new.error != nil else { return new }
                // Old figures may belong to another account after signing out or changing plan.
                let same = new.error?.hasPrefix("Not signed in") != true && (new.plan == nil || new.plan == old.plan)
                return PlanUsage(plan: new.plan ?? (same ? old.plan : nil), version: new.version ?? old.version,
                                 limits: same ? old.limits : [], error: new.error)
            }
            self.claude = merge(a, self.claude)
            self.codex = merge(b, self.codex)
            if a.error == nil || b.error == nil { self.updated = Date() }
            self.busy = false
        }
    }

    private final class Read: Operation, @unchecked Sendable {
        let read: () -> PlanUsage
        var usage = PlanUsage()
        init(_ read: @escaping () -> PlanUsage) { self.read = read }
        override func main() { usage = read() }
    }

    static func left(_ date: Date, now: Date = Date()) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return "now" }
        if seconds >= 86400 { return "\(Int(seconds / 86400))d" }
        if seconds >= 3600 { return "\(Int(seconds / 3600))h" }
        return "\(Int(ceil(seconds / 60)))m"
    }

    static func parseClaude(_ text: String, now: Date = Date()) -> [PlanLimit] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let m = line.wholeMatch(of: #/Current ([^:]+):\s*(\d+(?:\.\d+)?)% used\b(.*)/#),
                  let percent = Double(m.2) else { return nil }
            var title = String(m.1)
            if title == "session" { title = "5-hour limit" }
            else if let week = title.wholeMatch(of: #/week \((.+)\)/#) { title = "Weekly · " + week.1 }
            let reset = m.3.split(separator: "resets", maxSplits: 1, omittingEmptySubsequences: false)
            return PlanLimit(title: title, used: min(1, percent / 100),
                             resets: reset.count == 2 ? resetDate(String(reset[1]), now) : nil)
        }
    }

    private static func resetDate(_ text: String, _ now: Date) -> Date? {
        guard let m = text.wholeMatch(of: #/\s*(?:([A-Za-z]+) (\d{1,2})(?:,? (\d{4}))? )?(?:at )?(\d{1,2})(?::(\d{2}))?\s*([aApP][mM])(?: \(([^)]+)\))?\s*/#),
              let zone = m.7.map({ TimeZone(identifier: String($0)) }) ?? TimeZone.current,
              let hour = Int(m.4), (1...12).contains(hour) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.locale = Locale(identifier: "en_US_POSIX"); cal.timeZone = zone
        var parts = cal.dateComponents([.year, .month, .day], from: now)
        parts.hour = hour % 12 + (m.6.lowercased() == "pm" ? 12 : 0)
        parts.minute = m.5.flatMap { Int($0) } ?? 0
        if let month = m.1 {
            let names = cal.shortMonthSymbols + cal.monthSymbols
            guard let i = names.firstIndex(where: { $0.lowercased() == month.lowercased() }) else { return nil }
            parts.month = i % 12 + 1
            parts.day = m.2.flatMap { Int($0) }
            if let year = m.3 { parts.year = Int(year) }
        }
        if m.1 != nil && m.3 == nil {
            let year = cal.component(.year, from: now)
            for y in (year - 1)...(year + 1) {
                parts.year = y
                if parts.isValidDate(in: cal), let date = cal.date(from: parts), date >= now - 300 { return date }
            }
            return nil
        }
        guard parts.isValidDate(in: cal), let date = cal.date(from: parts) else { return nil }
        if m.1 == nil && date < now - 300 { return cal.date(byAdding: .day, value: 1, to: date) }
        return date
    }

    private static let empty = "No plan limits to show"

    static func parseCodex(_ line: String) -> PlanUsage? {
        struct Window: Decodable { var usedPercent: Double, windowDurationMins: Int?, resetsAt: Double? }
        struct Rates: Decodable { var primary, secondary: Window?; var planType: String? }
        struct Result: Decodable { var rateLimits: Rates? }
        struct Reply: Decodable { var id: Int; var result: Result?; var error: Failure? }
        struct Failure: Decodable { var message: String? }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(line.utf8)), reply.id == 2 else { return nil }
        if let error = reply.error {
            let message = error.message?.lowercased() ?? ""
            let login = ["sign in", "logged in", "login", "unauthorized", "authentication"].contains { message.contains($0) }
            return PlanUsage(error: login ? "Not signed in to Codex" : "Couldn’t read Codex usage")
        }
        guard let rates = reply.result?.rateLimits else { return PlanUsage(error: empty) }
        var usage = PlanUsage(plan: rates.planType?.capitalized)
        for (i, item) in [rates.primary, rates.secondary].enumerated() {
            guard let w = item else { continue }
            let mins = w.windowDurationMins ?? (i == 0 ? 300 : 10080)
            let title: String
            if mins == 10080 { title = "Weekly limit" }
            else if mins % 1440 == 0 { title = "\(mins / 1440)-day limit" }
            else if mins % 60 == 0 { title = "\(mins / 60)-hour limit" }
            else { title = "\(mins)-minute limit" }
            usage.limits.append(PlanLimit(title: title, used: max(0, min(1, w.usedPercent / 100)),
                                          resets: w.resetsAt.map { Date(timeIntervalSince1970: $0) }))
        }
        if usage.limits.isEmpty { usage.error = empty }
        return usage
    }

    private static func version(_ path: String) -> String? {
        run(path, ["--version"], timeout: 4) { data in
            String(decoding: data, as: UTF8.self).firstMatch(of: #/\d+\.\d+\.\d+/#).map { String($0.0) }
        }
    }

    private static func readClaude() -> PlanUsage {
        struct Status: Decodable { var subscriptionType: String?, loggedIn: Bool? }
        struct Reply: Decodable { var is_error: Bool, result: String }
        guard let path = claudePath else { return PlanUsage(error: "Claude Code isn’t installed") }
        let status = run(path, ["auth", "status"], timeout: 5) { try? JSONDecoder().decode(Status.self, from: $0) }
        var usage = PlanUsage(plan: status?.subscriptionType?.capitalized, version: version(path))
        if status?.loggedIn == false { usage.error = "Not signed in to Claude Code"; return usage }
        let args = ["-p", "/usage", "--output-format", "json", "--no-session-persistence", "--safe-mode", "--strict-mcp-config"]
        guard let reply = run(path, args, timeout: 20, decode: { try? JSONDecoder().decode(Reply.self, from: $0) }) else {
            usage.error = "Claude Code didn’t answer"; return usage
        }
        if reply.is_error { usage.error = "Couldn’t read Claude Code usage"; return usage }
        usage.limits = parseClaude(reply.result)
        if usage.limits.isEmpty { usage.error = empty }
        return usage
    }

    private static func readCodex() -> PlanUsage {
        guard let path = codexPath else { return PlanUsage(error: "Codex isn’t installed") }
        let request = """
        {"id":1,"method":"initialize","params":{"clientInfo":{"name":"crowsnest","version":"1.0"}}}
        {"method":"initialized"}
        {"id":2,"method":"account/rateLimits/read"}

        """
        var usage = run(path, ["app-server"], timeout: 15, request: request) {
            parseCodex(String(decoding: $0, as: UTF8.self))
        } ?? PlanUsage(error: "Codex didn’t answer")
        usage.version = version(path)
        return usage
    }

    private static let lock = NSLock()
    private static var started = Set<pid_t>()

    static func isOwn(_ pid: pid_t) -> Bool {
        lock.withLock { started.contains(pid) }
    }

    private static func run<T>(_ path: String, _ args: [String], timeout: Double, request: String? = nil,
                               decode: (Data) -> T?) -> T? {
        let p = Process(), out = Pipe(), input = request == nil ? nil : Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        var env = ProcessInfo.processInfo.environment.filter {
            $0.key != "CLAUDECODE" && !$0.key.hasPrefix("CLAUDE_CODE_") && $0.key != "REX_BLOCK"
        }
        env["PATH"] = Shell.path.joined(separator: ":")
        env["LC_ALL"] = "en_US.UTF-8"
        p.environment = env
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        if let input { p.standardInput = input } else { p.standardInput = FileHandle.nullDevice }
        let deadline = DispatchTime.now() + timeout
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        // A session can appear before run() returns. Make the scanner wait for registration.
        do {
            try lock.withLock {
                try p.run()
                started.insert(p.processIdentifier)
            }
        } catch { return nil }
        let pid = p.processIdentifier
        defer {
            try? input?.fileHandleForWriting.close()
            try? out.fileHandleForReading.close()
            if p.isRunning {
                p.terminate()
                if exited.wait(timeout: .now() + 0.25) == .timedOut && p.isRunning { kill(pid, SIGKILL) }
            }
            p.waitUntilExit()
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                lock.withLock { _ = started.remove(pid) }
            }
        }
        if let input, let request {
            let fd = input.fileHandleForWriting.fileDescriptor
            guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0,
                  request.withCString({ write(fd, $0, request.utf8.count) }) == request.utf8.count else { return nil }
        }
        var data = Data(), buf = [UInt8](repeating: 0, count: 8192)
        var pipe = pollfd(fd: out.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            let ms = Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000)
            let ready = poll(&pipe, 1, ms)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let count = Darwin.read(pipe.fd, &buf, buf.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 {
                guard exited.wait(timeout: deadline) == .success else { return nil }
                return decode(data)
            }
            data.append(buf, count: count)
            if request != nil {
                while let end = data.firstIndex(of: 10) {
                    if let result = decode(data.prefix(upTo: end)) { return result }
                    data.removeSubrange(...end)
                }
            }
        }
    }
}
