import AppKit

enum StorageTab: String, CaseIterable { case folders = "Folders", files = "Largest files" }

struct Volume: Identifiable {
    var id: String { path }
    var path: String, name: String
    var total: Int64, free: Int64
    var readOnly = false
    var used: Double { total > 0 ? Double(total - free) / Double(total) : 0 }
    var isLow: Bool { used > 0.9 }
}

struct StorageRow: Identifiable {
    var id: String { path }
    var name: String, path: String
    var bytes: UInt64
    var dir: UInt32?       // nil for a file
}

/// Owns the memory of one scan.
final class Scan {
    let ptr: OpaquePointer
    let title: String
    init(_ path: String, _ title: String) { ptr = pk_new(path); self.title = title }
    deinit { pk_free(ptr) }

    func path(_ d: UInt32) -> String {
        var buf = [CChar](repeating: 0, count: 16 * 1024)
        return pk_path(ptr, d, &buf, Int32(buf.count)) > 0 ? String(cString: buf) : ""
    }
    func folder(_ d: UInt32) -> pk_dir { pk_dirs(ptr)[Int(d)] }

    func rows(_ d: UInt32) -> [StorageRow] {
        let base = path(d), prefix = base == "/" ? "/" : base + "/"
        var out: [StorageRow] = []
        var c = folder(d).first_child
        while c != 0 {
            let f = folder(c)
            if f.bytes > 0 {
                let n = String(cString: f.name)
                out.append(StorageRow(name: n, path: prefix + n, bytes: f.bytes, dir: c))
            }
            c = f.next
        }
        // The scan keeps only totals for files, so list this one folder again.
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .totalFileAllocatedSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: base), includingPropertiesForKeys: Array(keys))) ?? []
        for u in urls {
            guard let v = try? u.resourceValues(forKeys: keys), v.isDirectory == false,
                  let s = v.totalFileAllocatedSize, s > 0 else { continue }
            out.append(StorageRow(name: u.lastPathComponent, path: prefix + u.lastPathComponent, bytes: UInt64(s)))
        }
        return Array(out.sorted { $0.bytes > $1.bytes }.prefix(100))
    }

    func largest() -> [StorageRow] {
        var p: UnsafePointer<pk_file>?
        let n = Int(pk_top_files(ptr, &p))
        return (0..<n).map { i in
            let name = String(cString: p![i].name), dir = path(p![i].dir)
            return StorageRow(name: name, path: (dir == "/" ? "" : dir) + "/" + name, bytes: p![i].bytes)
        }
    }
}

final class StorageModel: ObservableObject {
    @Published var volumes: [Volume] = []
    @Published var scan: Scan?             // the finished scan being shown
    @Published var running: Scan?
    @Published var seenFiles: UInt64 = 0
    @Published var seenBytes: UInt64 = 0
    @Published var seconds = 0.0
    @Published var trail: [UInt32] = [0]   // open folder, from the root
    @Published var rows: [StorageRow] = []
    @Published var largest: [StorageRow] = []
    @Published var message: String?
    @Published var tab = StorageTab.folders
    var startup: Volume? { volumes.first }
    private var timer: Timer?
    private var progress: Timer?
    private let queue = DispatchQueue(label: "volumes", qos: .utility)

    func start() {
        refresh()
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refresh() {
        queue.async { [weak self] in
            let v = StorageModel.readVolumes()
            DispatchQueue.main.async { self?.volumes = v }
        }
    }

    static func readVolumes() -> [Volume] {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeIsLocalKey, .volumeIsReadOnlyKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []
        return urls.compactMap { u -> Volume? in
            guard let v = try? u.resourceValues(forKeys: keys), v.volumeIsLocal == true,
                  let total = v.volumeTotalCapacity, total > 0 else { return nil }
            // Like Finder: counts space macOS frees when needed. Only some disks report it.
            let important = v.volumeAvailableCapacityForImportantUsage ?? 0
            return Volume(path: u.path, name: v.volumeName ?? u.lastPathComponent, total: Int64(total),
                          free: important > 0 ? important : Int64(v.volumeAvailableCapacity ?? 0),
                          readOnly: v.volumeIsReadOnly ?? false)
        }.sorted { ($0.path == "/" ? 0 : 1, $0.name) < ($1.path == "/" ? 0 : 1, $1.name) }
    }

    // MARK: Scanning

    func scanHome() { begin(NSHomeDirectory(), "Home") }
    /// The startup disk's writable part. The rest is macOS itself, which cannot be cleaned up.
    func scanDisk() { begin("/System/Volumes/Data", startup?.name ?? "Disk") }
    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.prompt = "Scan"
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK, let u = p.url { begin(u.path, u.lastPathComponent) }
    }

    func begin(_ path: String, _ title: String) {
        cancel()
        let s = Scan(path, title), t0 = DispatchTime.now()
        running = s
        message = nil
        seenFiles = 0; seenBytes = 0
        progress = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.seenFiles = pk_files_seen(s.ptr)
            self?.seenBytes = pk_bytes_seen(s.ptr)
        }
        RunLoop.main.add(progress!, forMode: .common)
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = pk_run(s.ptr, 0)
            let sec = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
            let rows = ok ? s.rows(0) : [], largest = ok ? s.largest() : []
            DispatchQueue.main.async {
                guard self.running === s else { return }      // cancelled or replaced
                self.progress?.invalidate()
                self.running = nil
                guard ok else { self.message = "Couldn’t read \(title)."; return }
                self.scan = s; self.seconds = sec
                self.trail = [0]; self.rows = rows; self.largest = largest
                self.refresh()
            }
        }
    }

    func cancel() {
        if let r = running { pk_cancel(r.ptr) }
        progress?.invalidate()
        running = nil
    }

    func open(_ d: UInt32) { show(trail + [d]) }
    func back() { if trail.count > 1 { show(Array(trail.dropLast())) } }
    private func show(_ t: [UInt32]) {
        guard let s = scan else { return }
        trail = t
        rows = []
        DispatchQueue.global(qos: .userInitiated).async {
            let r = s.rows(t.last!)
            DispatchQueue.main.async { if self.scan === s, self.trail == t { self.rows = r } }
        }
    }

    func reveal(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }

    /// "124 GB", or "124G" when short. Decimal units, like Finder.
    static func size(_ bytes: Double, short: Bool = false) -> String {
        var v = bytes, i = 0
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        while v >= 999.5, i < units.count - 1 { v /= 1000; i += 1 }
        let n = String(format: i == 0 || v >= 99.95 || (short && i < 4) ? "%.0f" : "%.1f", v)
        return short ? n + units[i].prefix(1) : "\(n) \(units[i])"
    }
}
