import Foundation

struct Day: Codable, Equatable, Identifiable {
    var id: String { day }
    var day: String                    // 2026-12-23
    var down: UInt64 = 0, up: UInt64 = 0
    var free: Int64?, total: Int64?    // startup disk
    var health: Double?, cycles: Int?
    var date: Date { Day.format.date(from: day) ?? .distantPast }

    static let format: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

/// One line of figures per day, in a file on this Mac.
final class HistoryModel: ObservableObject {
    static let standardFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Crowsnest/history.json")
    static let keep = 2 * 366
    @Published private(set) var days: [Day] = []
    @Published var message: String?
    var saves = true
    let file: URL
    private var counted = Counters()       // traffic that is already in `days`
    private var recorded = -1e9, saved = now()

    init(sample: [Day]) {
        file = URL(fileURLWithPath: "/dev/null")
        saves = false
        days = sample
    }

    init(file: URL = HistoryModel.standardFile) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        if let d = try? Data(contentsOf: file), let list = try? JSONDecoder().decode([Day].self, from: d) { days = list; return }
        // Keep a file that can't be read, instead of writing over it.
        let aside = file.deletingPathExtension().appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970)).json")
        do { try FileManager.default.moveItem(at: file, to: aside); message = "The history couldn’t be read. It was kept as \(aside.lastPathComponent), and a new one was started." }
        catch { saves = false; message = "The history couldn’t be read, so nothing is being recorded." }
    }

    /// Called every second; does something once a minute.
    func tick(_ h: Hub) {
        guard saves, now() - recorded >= 60 else { return }
        recorded = now()
        h.battery.refresh(every: 300)
        record(Date(), traffic: h.network.total, disk: h.storage.startup, battery: h.battery.state)
        if now() - saved >= 300 { save() }
    }

    func record(_ date: Date, traffic: Counters, disk: Volume?, battery: BatteryState?) {
        let key = Day.format.string(from: date)
        var d = days.first { $0.day == key } ?? Day(day: key)
        d.down += traffic.rx - counted.rx; d.up += traffic.tx - counted.tx
        counted = traffic
        if let v = disk { d.free = v.free; d.total = v.total }
        if let b = battery { d.health = b.health ?? d.health; d.cycles = b.cycles }
        var all = days.filter { $0.day != key } + [d]
        all.sort { $0.day < $1.day }
        days = Array(all.suffix(HistoryModel.keep))
    }

    func save() {
        guard saves, !days.isEmpty else { return }
        saved = now()
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let e = JSONEncoder()
            e.outputFormatting = [.sortedKeys]
            try e.encode(days).write(to: file, options: .atomic)
        } catch { message = "The history couldn’t be saved: \(error.localizedDescription)" }
    }

    func delete() {
        do {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            days = []; message = nil; recorded = -1e9
        } catch { message = "The history couldn’t be deleted: \(error.localizedDescription)" }
    }
}
