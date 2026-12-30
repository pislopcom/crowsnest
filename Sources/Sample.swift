import Foundation

/// Fixed for the whole process, before any model or view can read its initial values.
enum Sample {
    static let enabled = option("--render") != nil && CommandLine.arguments.contains("--sample")
    static var defaults: UserDefaults? { enabled ? nil : .standard }
    static let noon = ISO8601DateFormatter().date(from: "2026-12-29T12:00:00Z")!
    static var date: Date { enabled ? noon : Date() }

    static var days: [Day] {
        (0..<30).reversed().map { i in
            let day = Day.format.string(from: noon - Double(i) * 86400)
            let gb = UInt64(4 + (i * 7) % 13) * 1_000_000_000
            let free = Int64(184 + i + i * 5 % 9) * 1_000_000_000
            return Day(day: day, down: gb, up: gb / 6, free: free, total: 500_000_000_000,
                       health: i > 16 ? 0.97 : 0.96, cycles: 128 - i / 2)
        }
    }

    static func populate(_ h: Hub) {
        for tool in [h.processor, h.battery, h.awake, h.agents, h.projects, h.containers, h.ports] as [Tool] {
            tool.loaded = true
        }
        let n = h.network
        for i in 0..<NetworkModel.window {
            let x = Double(i), jitter = Double((i * i * 13 + i * 7) % 37) / 100
            let wave = 1 + sin(x / 7) * 0.5 + cos(x / 2) * 0.2 + jitter
            n.history.append(Rate(down: wave * 4_500_000, up: (1.4 + sin(x / 4) + jitter) * 640_000))
            h.processor.history.append(0.12 * wave + Double(i * 17 % 11) / 100)
        }
        n.total = Counters(rx: 4_200_000_000, tx: 690_000_000)
        n.publicIP = "203.0.113.42"
        n.links = [
            Link(id: "en0", name: "Wi-Fi", device: "en0", v4: ["192.0.2.12"], isUp: true, state: .active, rate: n.rate),
            Link(id: "utun4", name: "Mullvad", device: "utun4", v4: ["198.51.100.8"], isUp: true, isTunnel: true, state: .defaultRoute, rate: n.rate)]
        n.owners.details["utun4"] = "Amsterdam"
        n.apps = [AppUsage(name: "Safari", rate: Rate(down: n.rate.down * 0.8, up: n.rate.up * 0.9)),
                  AppUsage(name: "Music", rate: Rate(down: 128_000, up: 800))]
        h.processor.memory.used = 9_600_000_000
        h.processor.apps = [AppLoad(name: "Safari", cpu: 0.06, memory: 1_800_000_000),
                            AppLoad(name: "Terminal", cpu: 0.03, memory: 460_000_000)]
        h.storage.volumes = [Volume(path: "/", name: "Macintosh HD", total: 500_000_000_000, free: 184_000_000_000)]
        h.battery.state = BatteryState(percent: 78, cycles: 128, designCycles: 1000, health: 0.96, watts: -8.4, minutes: 322)
        h.battery.users = [EnergyUser(name: "Safari", impact: 14.2), EnergyUser(name: "Music", impact: 3.7)]
        h.awake.until = .working
        let web = "~/Projects/website", notes = "~/Projects/notes"
        h.agents.list = [
            Agent(id: "1", tool: "Codex", name: "Update the homepage", folder: web, busy: true, since: noon - 240),
            Agent(id: "2", tool: "Claude", name: "Add search", folder: notes, busy: false, since: noon - 900)]
        h.projects.list = [
            Project(path: web, branch: "homepage", changed: 3, unpushed: 1, stashes: 0, hasRemote: true, lastCommit: noon - 1800),
            Project(path: notes, branch: "main", changed: 0, unpushed: 0, stashes: 0, hasRemote: false, lastCommit: noon - 7200),
            Project(path: "~/Projects/calendar", branch: "main", changed: 0, unpushed: 0, stashes: 0, hasRemote: true, lastCommit: noon - 86400)]
        h.containers.machine = .init(name: "default", running: true, detail: "4 CPUs, 8 GB")
        h.containers.list = [
            Container(id: "1", name: "database", image: "postgres:17", state: "running", status: "Up 2 hours", group: "website", hostPorts: [5432], usage: "1% · 220 MB"),
            Container(id: "2", name: "cache", image: "redis:7", state: "running", status: "Up 2 hours", group: "website", hostPorts: [6379], usage: "0% · 18 MB")]
        h.ports.list = [
            Listener(pid: 412, port: 3000, name: "node", path: "/usr/local/bin/node", folder: web, open: true, isColima: false),
            Listener(pid: 531, port: 5432, name: "Colima", path: "/usr/local/bin/colima", folder: "/", open: false, isColima: true),
            Listener(pid: 531, port: 6379, name: "Colima", path: "/usr/local/bin/colima", folder: "/", open: false, isColima: true)]
    }
}
