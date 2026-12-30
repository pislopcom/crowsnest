import AppKit
import SQLite3

struct Used: Identifiable, Equatable {
    var id: String { name }
    var name: String, bytes: Counters
}
struct UsedTime: Identifiable {
    var id: Date { date }
    var date: Date, bytes: Counters, apps: [Used]      // apps with the most traffic first
}
struct UsageReport {
    var links: [Used] = []         // without the overall figure
    var overall = Counters()
    var apps: [Used] = []          // of the chosen interface
    var other = Counters()         // traffic of the chosen interface that belongs to no known app
    var times: [UsedTime] = []     // hours or days, oldest first
}

enum UsageSpan: String, CaseIterable {
    case day = "24 hours", week = "7 days", month = "30 days", year = "1 year"
    var byHour: Bool { self == .day }
    var unit: Calendar.Component { byHour ? .hour : .day }
    func range(_ date: Date = Sample.date) -> ClosedRange<Date> {
        let c = Calendar.current, count: Int
        switch self { case .day: count = 24; case .week: count = 7; case .month: count = 30; case .year: count = 365 }
        let last = c.dateInterval(of: unit, for: date)!
        return c.date(byAdding: unit, value: 1 - count, to: last.start)!...last.end
    }
}

/// Bytes per hour, interface and app. Use from one queue only.
final class UsageStore {
    static let overall = "*"        // all hardware interfaces together
    static let keepDays = 2 * 366
    private var db: OpaquePointer?
    private(set) var message: String?

    init(path: String) {
        if path != ":memory:" { try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true) }
        if open(path) { return }
        let code = sqlite3_errcode(db)
        close()
        // Keep a file that can't be read, instead of writing over it.
        if code == SQLITE_NOTADB || code == SQLITE_CORRUPT {
            let aside = (path as NSString).deletingPathExtension + ".damaged-\(Int(Date().timeIntervalSince1970)).sqlite"
            if (try? FileManager.default.moveItem(atPath: path, toPath: aside)) != nil, open(path) {
                message = "The data use log couldn’t be read. It was kept as \((aside as NSString).lastPathComponent), and a new one was started."
                return
            }
            close()
        }
        message = "The data use log couldn’t be opened, so nothing is being recorded."
    }
    deinit { close() }
    private func close() { sqlite3_close_v2(db); db = nil }

    private func open(_ path: String) -> Bool {
        guard sqlite3_open(path, &db) == SQLITE_OK else { return false }
        sqlite3_busy_timeout(db, 2000)
        return run("""
            CREATE TABLE IF NOT EXISTS usage(hour INTEGER, link TEXT, app TEXT, down INTEGER, up INTEGER, PRIMARY KEY(hour, link, app)) WITHOUT ROWID
            """)
    }

    /// Runs one statement, and hands over each row it returns.
    @discardableResult
    private func run(_ sql: String, _ values: [Any] = [], _ row: (OpaquePointer) -> Void = { _ in }) -> Bool {
        var s: OpaquePointer?
        guard db != nil, sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { return false }
        defer { sqlite3_finalize(s) }
        for (i, v) in values.enumerated() {
            if let n = v as? Int64 { sqlite3_bind_int64(s, Int32(i + 1), n) }
            else { sqlite3_bind_text(s, Int32(i + 1), "\(v)", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        }
        while true {
            switch sqlite3_step(s) {
            case SQLITE_ROW: row(s)
            case SQLITE_DONE: return true
            default: return false
            }
        }
    }
    private static func text(_ s: OpaquePointer, _ i: Int32) -> String { sqlite3_column_text(s, i).map { String(cString: $0) } ?? "" }
    private static func bytes(_ s: OpaquePointer, _ i: Int32) -> Counters {
        Counters(rx: UInt64(max(0, sqlite3_column_int64(s, i))), tx: UInt64(max(0, sqlite3_column_int64(s, i + 1))))
    }
    private static func hour(_ d: Date) -> Int64 { Int64(floor(d.timeIntervalSince1970 / 3600)) }

    /// An empty app stands for all traffic of the interface, as counted by macOS.
    func add(_ date: Date, _ rows: [(link: String, app: String, bytes: Counters)]) -> Bool {
        guard run("BEGIN IMMEDIATE") else { return false }
        for r in rows where r.bytes.rx + r.bytes.tx > 0 {
            guard run("""
                INSERT INTO usage VALUES(?, ?, ?, ?, ?) ON CONFLICT DO UPDATE SET down = down + excluded.down, up = up + excluded.up
                """, [UsageStore.hour(date), r.link, r.app, Int64(clamping: r.bytes.rx), Int64(clamping: r.bytes.tx)]) else { run("ROLLBACK"); return false }
        }
        if run("COMMIT") { return true }
        run("ROLLBACK")
        return false
    }
    func trim(_ date: Date = Date()) { run("DELETE FROM usage WHERE hour < ?", [UsageStore.hour(date) - Int64(UsageStore.keepDays * 24)]) }
    func delete() -> Bool { run("DELETE FROM usage") && run("VACUUM") }

    func report(_ span: UsageSpan, link: String, _ date: Date = Date()) -> UsageReport {
        var r = UsageReport()
        let range = span.range(date), from = UsageStore.hour(range.lowerBound), all = link == UsageStore.overall
        run("SELECT link, sum(down), sum(up) FROM usage WHERE hour >= ? AND app = '' GROUP BY link", [from]) { s in
            let u = Used(name: UsageStore.text(s, 0), bytes: UsageStore.bytes(s, 1))
            if u.name == UsageStore.overall { r.overall = u.bytes } else { r.links.append(u) }
        }
        r.links.sort { $0.bytes.sum > $1.bytes.sum }
        var times: [Date: (Counters, [String: Counters])] = [:], apps: [String: Counters] = [:]
        // The overall figure covers the apps on every interface.
        run("""
            SELECT hour, app, sum(down), sum(up) FROM usage WHERE hour >= ? AND (link = ? OR (? AND app <> '')) GROUP BY hour, app
            """, [from, link, Int64(all ? 1 : 0)]) { s in
            let hour = Date(timeIntervalSince1970: Double(sqlite3_column_int64(s, 0)) * 3600), app = UsageStore.text(s, 1), b = UsageStore.bytes(s, 2)
            let start = span.byHour ? hour : Calendar.current.startOfDay(for: hour)
            if app.isEmpty { times[start, default: (Counters(), [:])].0.add(b) } else {
                times[start, default: (Counters(), [:])].1[app, default: Counters()].add(b)
                apps[app, default: Counters()].add(b)
            }
        }
        func sorted(_ d: [String: Counters]) -> [Used] { d.map { Used(name: $0.key, bytes: $0.value) }.sorted { $0.bytes.sum > $1.bytes.sum } }
        r.apps = sorted(apps)
        r.times = times.map { UsedTime(date: $0.key, bytes: $0.value.0, apps: Array(sorted($0.value.1).prefix(3))) }.sorted { $0.date < $1.date }
        if !all, let total = r.links.first(where: { $0.name == link })?.bytes {
            let known = r.apps.reduce(into: Counters()) { $0.add($1.bytes) }
            r.other = Counters(rx: total.rx > known.rx ? total.rx - known.rx : 0, tx: total.tx > known.tx ? total.tx - known.tx : 0)
        }
        return r
    }

    /// What each app used in the hour of `date`, without VPN apps: theirs is the traffic of the other apps.
    func hourApps(_ date: Date = Date()) -> [Used] {
        var links = Set<String>(), apps: [String: Counters] = [:]
        run("SELECT link, app, down, up FROM usage WHERE hour = ?", [UsageStore.hour(date)]) { s in
            let link = UsageStore.text(s, 0), app = UsageStore.text(s, 1)
            if !link.isEmpty { links.insert(link.lowercased()) }
            if !app.isEmpty { apps[app, default: Counters()].add(UsageStore.bytes(s, 2)) }
        }
        // A tunnel is named after its app: "Mullvad" belongs to "Mullvad VPN".
        return apps.filter { a in !links.contains { a.key.lowercased().hasPrefix($0) } }.map { Used(name: $0.key, bytes: $0.value) }
    }

    func csv() -> String {
        func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        var out = "hour,interface,app,bytes_down,bytes_up\n"
        run("SELECT hour, link, app, down, up FROM usage ORDER BY hour, link, app") { s in
            let b = UsageStore.bytes(s, 3), link = UsageStore.text(s, 1), app = UsageStore.text(s, 2)
            out += "\(f.string(from: Date(timeIntervalSince1970: Double(sqlite3_column_int64(s, 0)) * 3600))),"
                + "\(quoted(link == UsageStore.overall ? "Overall" : link.isEmpty ? "Unknown" : link)),\(quoted(app.isEmpty ? "(all)" : app)),\(b.rx),\(b.tx)\n"
        }
        return out
    }
}

/// Keeps the log of data use, and reads it for the page.
final class UsageModel: ObservableObject {
    static let standardFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Crowsnest/usage.sqlite").path
    @Published var span = UsageSpan.day { didSet { read() } }
    @Published var link = UsageStore.overall { didSet { read() } }
    @Published private(set) var report: UsageReport?
    @Published private(set) var message: String?
    private(set) var thisHour: (day: String, apps: [Used])?     // for the alerts, as of the last save
    var saves = true
    private let queue = DispatchQueue(label: "usage", qos: .utility)
    private var store: UsageStore?         // opened when first needed, on the queue
    private var path = Sample.enabled ? ":memory:" : UsageModel.standardFile
    private var saved = now(), wasShown = false, busy = false, asked = 0
    // On the queue only:
    private var names: [String: String] = [:]
    private var countsTwice: Bool?

    private func opened() -> UsageStore {
        if let store { return store }
        let s = UsageStore(path: path)
        s.trim()
        store = s
        if let m = s.message { DispatchQueue.main.async { self.message = m } }
        return s
    }

    /// Called every second. Writes once a minute, or more often while the page is open.
    func tick(_ h: Hub, shown: Bool) {
        if shown && !wasShown { read() }
        wasShown = shown
        guard saves, !busy, now() - saved >= (shown ? 10 : 60) else { return }
        save(h.network, shown: shown)
    }

    private func save(_ n: NetworkModel, shown: Bool, quitting: Bool = false) {
        saved = now(); busy = true
        let (links, apps) = n.takeUsed()
        queue.async {
            // utun numbers are handed out again and again, so ask who has them now. There is no time for that when quitting.
            let owners = quitting ? nil : TunnelOwners.load()
            if let o = owners { self.names.merge(Network.labels()) { $1 }; self.names.merge(o.names) { $1 } }
            let devices = Network.counters()
            // Also while it is still connecting. By name, as the owners only give a device for a working connection.
            if let dev = devices.keys.first(where: { self.names[$0] == "Mullvad" }) {
                // At first, all traffic since the Mac started tells.
                let c = self.countsTwice == nil ? devices : links
                self.countsTwice = self.countsTwice == true || UsageModel.isCountedTwice(c[dev] ?? Counters(), of: c)
            }
            let twice = self.countsTwice == true
            let rows = UsageModel.rows(links, apps, names: self.names, twice: twice)
            // A closed tunnel's number can go to another one, so its name is only kept for this last time.
            self.names = self.names.filter { devices[$0.key] != nil }
            let store = self.opened(), date = Date(), ok = rows.isEmpty || store.add(date, rows)
            let hour = (day: Day.format.string(from: date), apps: store.hourApps(date))
            DispatchQueue.main.async {
                self.busy = false
                self.thisHour = hour
                n.countsTwice = twice
                if !ok { n.putBack(links, apps) }
                let failed = "The latest data use couldn’t be saved. Trying again."
                if !ok, self.message == nil { self.message = failed } else if ok, self.message == failed { self.message = nil }
                if shown { self.read() }
            }
        }
    }

    /// macOS counts Mullvad's downloads twice on its tunnel. What comes through a tunnel can't be more than what
    /// came in over the hardware, so that gives it away.
    static func isCountedTwice(_ tunnel: Counters, of all: [String: Counters]) -> Bool {
        let hardware = all.filter { Network.isPhysical($0.key) }.reduce(0) { $0 + Double($1.value.rx) }
        return tunnel.rx > 200_000 && Double(tunnel.rx) > hardware * 1.3
    }

    static func rows(_ links: [String: Counters], _ apps: [AppLink: Counters], names: [String: String], twice: Bool) -> [(link: String, app: String, bytes: Counters)] {
        var out: [(link: String, app: String, bytes: Counters)] = [], overall = Counters()
        func name(_ dev: String) -> String { names[dev] ?? (dev == "awdl0" ? "AirDrop and Handoff" : dev) }
        for (dev, c) in links {
            if Network.isPhysical(dev) { overall.add(c) }
            out.append((name(dev), "", names[dev] == "Mullvad" && twice ? Counters(rx: c.rx / 2, tx: c.tx) : c))
        }
        out.append((UsageStore.overall, "", overall))
        for (k, c) in apps { out.append((name(k.device), k.app, c)) }
        return out.filter { $0.bytes.sum > 0 }
    }

    func read() {
        asked += 1
        let id = asked, span = span, link = link
        queue.async {
            let r = self.opened().report(span, link: link)
            DispatchQueue.main.async { if id == self.asked { self.report = r } }
        }
    }

    /// Waits a moment at most, so that quitting never hangs.
    func quit(_ n: NetworkModel) {
        guard saves else { return }
        save(n, shown: false, quitting: true)
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        _ = done.wait(timeout: .now() + 2)
    }

    func delete() {
        queue.async {
            let ok = self.opened().delete()
            DispatchQueue.main.async { self.message = ok ? nil : "The data use log couldn’t be deleted."; self.read() }
        }
    }

    func export() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "Crowsnest data use.csv"
        guard p.runModal() == .OK, let url = p.url else { return }
        queue.async {
            let text = self.opened().csv()
            do { try text.write(to: url, atomically: true, encoding: .utf8) }
            catch { DispatchQueue.main.async { self.message = "The file couldn’t be saved: \(error.localizedDescription)" } }
        }
    }

    /// For `--render`: made-up figures, and nothing is read from or written to the real log.
    func useSample() {
        saves = false; path = ":memory:"
        queue.sync {
            let s = opened(), names = ["en0": "Wi-Fi", "utun4": "Mullvad", "utun5": "Tailscale"]
            for h in 0..<(24 * 40) {
                let k = UInt64(1 + (h * 7) % 11) * 9_000_000
                _ = s.add(Sample.date.addingTimeInterval(Double(-h) * 3600), UsageModel.rows(
                    ["en0": Counters(rx: k * 12, tx: k * 2), "utun4": Counters(rx: k * 11, tx: k * 2), "utun5": Counters(rx: k / 9, tx: k / 5)],
                    [AppLink(device: "en0", app: "mullvad-daemon"): Counters(rx: k * 11, tx: k * 2), AppLink(device: "utun4", app: "Safari"): Counters(rx: k * 6, tx: k / 2),
                     AppLink(device: "utun4", app: "claude"): Counters(rx: k, tx: k), AppLink(device: "utun4", app: "Music"): Counters(rx: k * 3, tx: k / 90),
                     AppLink(device: "utun5", app: "ssh"): Counters(rx: k / 10, tx: k / 6)], names: names, twice: false))
            }
            if Sample.enabled { report = s.report(span, link: link, Sample.date) }
        }
    }
}
