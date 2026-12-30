import Foundation

struct AppLoad: Identifiable { var id: String { name }; var name: String; var cpu = 0.0, memory = 0.0 }   // share of the whole Mac, bytes

struct MemoryState {
    var used = 0.0, total = Sample.enabled ? 16 * 1_073_741_824.0 : Double(ProcessInfo.processInfo.physicalMemory), swapped = 0.0
    var pressure = 1                // as macOS rates it: 1 normal, 2 high, 4 critical
    var isTight: Bool { pressure > 1 }
    var words: String { pressure >= 4 ? "Critical" : pressure > 1 ? "High" : "Normal" }
}

/// The load and memory figures are a few quick system calls, so they are read every second, like the network speed.
/// The list of apps needs `top` and is only read for the page.
final class ProcessorModel: Tool {
    static let cores = Sample.enabled ? 8 : ProcessInfo.processInfo.activeProcessorCount
    @Published var history: [Double] = []        // share of all cores, one per second, newest last
    @Published var memory = MemoryState()
    @Published var apps: [AppLoad] = []
    var load: Double? { history.last }
    private var last: (busy: UInt64, all: UInt64)?
    private static let host = mach_host_self()

    func tick() {
        memory = ProcessorModel.readMemory()
        guard let t = ProcessorModel.ticks() else { return }
        defer { last = t }
        guard let l = last, t.all > l.all, t.busy >= l.busy else { return }
        history.append(Double(t.busy - l.busy) / Double(t.all - l.all))
        if history.count > NetworkModel.window { history.removeFirst() }
    }
    override func refresh() { load(ProcessorModel.readApps) { self.apps = $0 } }

    private static func ticks() -> (busy: UInt64, all: UInt64)? {
        var info = host_cpu_load_info()
        var n = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &n) }
        }
        guard ok == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks      // user, system, idle, nice
        let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)
        return (busy, busy + UInt64(t.2))
    }

    static func readMemory() -> MemoryState {
        var m = MemoryState(), v = vm_statistics64()
        var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &v) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(host, HOST_VM_INFO64, $0, &n) }
        }
        // Like Activity Monitor: files kept in memory only for speed don't count as used.
        if ok == KERN_SUCCESS {
            let own = Double(v.internal_page_count) - Double(v.purgeable_count)
            m.used = (own + Double(v.wire_count) + Double(v.compressor_page_count)) * Double(vm_kernel_page_size)
        }
        var level: Int32 = 1, size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 { m.pressure = Int(level) }
        var swap = xsw_usage()
        size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 { m.swapped = Double(swap.xsu_used) }
        return m
    }

    static func readApps() -> [AppLoad] {
        // The first sample has no rates yet, so take two.
        parse(Shell.run("/usr/bin/top", ["-l", "2", "-s", "1", "-stats", "pid,cpu,mem,command"]).out, cores: cores, name: programName)
    }
    static func parse(_ out: String, cores: Int, name: (pid_t, String) -> String) -> [AppLoad] {
        guard let r = out.range(of: "PID", options: .backwards) else { return [] }
        var sum: [String: AppLoad] = [:]
        for line in out[r.lowerBound...].split(separator: "\n").dropFirst() {
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard f.count == 4, let pid = pid_t(f[0]), let cpu = Double(f[1]) else { continue }
            let n = name(pid, f[3].trimmingCharacters(in: .whitespaces))
            if n == "top" { continue }
            sum[n, default: AppLoad(name: n)].cpu += cpu / 100 / Double(cores)
            sum[n]!.memory += bytes(f[2])
        }
        return Array(sum.values)
    }
    /// "515M-" -> 540016640. The sign only says that it changed.
    static func bytes(_ s: Substring) -> Double {
        let digits = s.prefix { $0.isNumber || $0 == "." }, unit = s.dropFirst(digits.count).first
        let power = unit.flatMap { "BKMGT".firstIndex(of: $0) }.map { "BKMGT".distance(from: "BKMGT".startIndex, to: $0) } ?? 0
        return (Double(digits) ?? 0) * pow(1024, Double(power))
    }
    /// Memory is counted in 1024s, unlike disks and network traffic.
    static func size(_ b: Double) -> String {
        let gb = b / 1_073_741_824
        return gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", b / 1_048_576)
    }
    static func percent(_ share: Double) -> String { "\(Int((share * 100).rounded()))%" }
}
