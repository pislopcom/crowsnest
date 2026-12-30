import Foundation
import IOKit

struct EnergyUser: Identifiable { var id: String { name }; var name: String; var impact: Double }

struct BatteryState {
    var percent = 0, cycles = 0, designCycles = 0
    var health: Double?             // share of the original capacity
    var watts = 0.0                 // positive while charging
    var plugged = false, charging = false
    var minutes: Int?               // until empty, or until full while charging
}

final class BatteryModel: Tool {
    @Published var state: BatteryState?
    @Published var users: [EnergyUser] = []

    override func refresh() { state = BatteryModel.read(); loaded = true }
    func refreshUsers() { load(BatteryModel.topUsers) { self.users = $0 } }

    static func read() -> BatteryState? {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(s, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let d = props?.takeRetainedValue() as? [String: Any] else { return nil }
        let data = d["BatteryData"] as? [String: Any] ?? [:]
        func int(_ k: String) -> Int? { ((d[k] ?? data[k]) as? NSNumber).map { Int($0.int64Value) } }
        var b = BatteryState()
        b.percent = int("CurrentCapacity") ?? 0
        b.cycles = int("CycleCount") ?? 0
        b.designCycles = int("DesignCycleCount9C") ?? 0
        if let full = int("AppleRawMaxCapacity"), let design = int("DesignCapacity"), design > 0 { b.health = Double(full) / Double(design) }
        b.watts = Double(int("Voltage") ?? 0) * Double(int("InstantAmperage") ?? int("Amperage") ?? 0) / 1e6
        b.plugged = d["ExternalConnected"] as? Bool ?? false
        b.charging = d["IsCharging"] as? Bool ?? false
        let m = b.charging ? int("AvgTimeToFull") : b.plugged ? nil : int("TimeRemaining")
        b.minutes = m.flatMap { $0 > 0 && $0 < 65535 ? $0 : nil }
        return b
    }

    /// `top` rates each process's energy use; the first sample has no rates, so take two.
    static func topUsers() -> [EnergyUser] {
        let out = Shell.run("/usr/bin/top", ["-l", "2", "-s", "1", "-n", "25", "-o", "power", "-stats", "pid,power,command"]).out
        guard let r = out.range(of: "PID", options: .backwards) else { return [] }
        var sum: [String: Double] = [:]
        for line in out[r.lowerBound...].split(separator: "\n").dropFirst() {
            let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard f.count == 3, let pid = pid_t(f[0]), let p = Double(f[1]) else { continue }
            let name = programName(pid, f[2].trimmingCharacters(in: .whitespaces))
            if name != "top" { sum[name, default: 0] += p }
        }
        return sum.filter { $0.value >= 0.5 }.map { EnergyUser(name: $0.key, impact: $0.value) }.sorted { $0.impact > $1.impact }
    }
}
