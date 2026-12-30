import Foundation
import UserNotifications

struct Notice: Equatable { var id: String, title: String, body: String; var page: Page }

enum Notify {
    static var enabled = true
    /// Returns what to show if macOS doesn't allow it.
    static func ask(_ done: @escaping (String?) -> Void) {
        guard enabled else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
            DispatchQueue.main.async { done(ok ? nil : "Notifications are off for Crowsnest in System Settings.") }
        }
    }
    static func send(_ n: Notice) {
        guard enabled else { return }
        let c = UNMutableNotificationContent()
        c.title = n.title; c.body = n.body; c.sound = .default
        c.userInfo = ["page": n.page.rawValue]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: n.id, content: c, trigger: nil))
    }
}

enum Warning: String, CaseIterable, Identifiable {
    case battery, disk, tunnel, port, container, data, upload
    var id: String { rawValue }
    var title: String {
        switch self {
        case .battery: return "The battery is low"
        case .disk: return "A disk is almost full"
        case .tunnel: return "Traffic stops going through a tunnel"
        case .port: return "A program opens a port to your network"
        case .container: return "A container stops"
        case .data: return "Data use passes \(AlertRules.dayLimit / 1_000_000_000) GB in a day"
        case .upload: return "An app uploads a lot"
        }
    }
    var about: String {
        switch self {
        case .battery: return "At \(AwakeModel.lowBattery)%, when not plugged in"
        case .disk: return "Over 90% used"
        case .tunnel: return "When you are online without it, also if you turned it off"
        case .port: return "One that other devices can reach"
        case .container: return "Unless you stop it in Crowsnest"
        case .data: return "Upload and download together, without counting tunnels twice"
        case .upload: return "Over \(AlertRules.uploadLimit / 1_000_000_000) GB in one clock hour. Needs apps to be recorded, under General"
        }
    }
}

/// Decides when something is news. Each problem is told once, until it is over.
struct AlertRules {
    static let dayLimit: UInt64 = 20_000_000_000, uploadLimit: UInt64 = 1_000_000_000
    var dataTold = ""                   // the day it was last told
    var uploadsTold = Set<String>()     // day and app
    var batteryTold = false
    var fullDisks = Set<String>()
    private var tunnel: String?, without = 0
    private var open: Set<String>?
    private var running: Set<String>?

    mutating func battery(_ b: BatteryState) -> Notice? {
        if b.plugged || b.percent >= AwakeModel.lowBattery + 5 { batteryTold = false }
        guard !b.plugged, b.percent <= AwakeModel.lowBattery, !batteryTold else { return nil }
        batteryTold = true
        return Notice(id: "battery", title: "Battery at \(b.percent)%", body: b.minutes.map { "\(duration($0)) left." } ?? "Plug in the Mac soon.", page: .battery)
    }

    mutating func disks(_ all: [Volume]) -> [Notice] {
        // Disk images are always full. The startup disk is where the system itself is read-only.
        all.filter { !$0.readOnly || $0.path == "/" }.compactMap { v in
            if v.used < 0.88 { fullDisks.remove(v.path) }
            guard v.isLow, fullDisks.insert(v.path).inserted else { return nil }
            return Notice(id: "disk \(v.path)", title: "\(v.name) is almost full", body: "\(StorageModel.size(Double(v.free))) free of \(StorageModel.size(Double(v.total))).", page: .storage)
        }
    }

    /// Called for each reading. Waits for three in a row, so that switching servers or waking up is not news.
    mutating func route(tunnel now: String?, online: Bool) -> Notice? {
        if let now { tunnel = now; without = 0; return nil }
        guard let old = tunnel, online else { without = 0; return nil }
        without += 1
        if without < 3 { return nil }
        tunnel = nil; without = 0
        return Notice(id: "tunnel", title: "No longer going through \(old)", body: "Your internet traffic now goes out directly.", page: .network)
    }

    mutating func ports(_ list: [Listener]) -> Notice? {
        if list.isEmpty { return nil }          // lsof failed: there is always something listening
        // macOS hands out ports from 49152 at random, so for those the program is what counts.
        func key(_ l: Listener) -> String { l.port >= 49152 ? l.name : "\(l.name):\(l.port)" }
        let now = list.filter(\.open)
        guard let known = open else { open = Set(now.map(key)); return nil }
        let new = now.filter { !known.contains(key($0)) }
        open = known.union(new.map(key))        // a server that restarts is not news again
        guard let l = new.first else { return nil }
        let who = l.isColima ? "A container" : l.name, more = Set(new.map(\.port)).count - 1
        return Notice(id: "port \(l.port)", title: "Port \(l.port) is open to your network",
                      body: "\(who) accepts connections from other devices\(more > 0 ? ", and \(more) more port\(more == 1 ? "" : "s") opened" : "").", page: .ports)
    }

    mutating func containers(_ list: [Container], machineOff: Bool, byUser: Set<String>) -> [Notice] {
        let before = running
        running = Set(list.filter { $0.running || $0.state == "restarting" }.map(\.id))
        guard let before, !before.isEmpty else { return [] }
        if machineOff {
            if byUser.contains(ContainersModel.machineID) { return [] }
            return [Notice(id: "colima", title: "Colima stopped", body: "\(before.count) container\(before.count == 1 ? " was" : "s were") running in it.", page: .containers)]
        }
        // One that is gone was removed on purpose.
        return list.filter { before.contains($0.id) && ["exited", "dead"].contains($0.state) && !byUser.contains($0.id) }.map {
            Notice(id: "container \($0.id)", title: "\($0.name) stopped", body: $0.status, page: .containers)
        }
    }

    mutating func data(_ d: Day) -> Notice? {
        guard d.down + d.up >= AlertRules.dayLimit, dataTold != d.day else { return nil }
        dataTold = d.day
        return Notice(id: "data", title: "\(NetworkModel.scale(Double(d.down + d.up))) of data used today",
                      body: "\(NetworkModel.scale(Double(d.down))) down, \(NetworkModel.scale(Double(d.up))) up.", page: .usage)
    }

    /// `apps` is what each app used in the current hour. An app is told once a day.
    mutating func uploads(_ apps: [Used], day: String) -> [Notice] {
        apps.filter { $0.bytes.tx >= AlertRules.uploadLimit && !uploadsTold.contains("\(day) \($0.name)") }.map { a in
            uploadsTold = uploadsTold.filter { $0.hasPrefix(day) }.union(["\(day) \(a.name)"])
            return Notice(id: "upload \(a.name)", title: "\(a.name) is uploading a lot", body: "\(NetworkModel.scale(Double(a.bytes.tx))) this hour.", page: .usage)
        }
    }

    /// Forgets what it knew, so that switching an alert back on starts afresh.
    mutating func reset(_ w: Warning) {
        switch w {
        case .battery: batteryTold = false
        case .disk: fullDisks = []
        case .tunnel: tunnel = nil; without = 0
        case .port: open = nil
        case .container: running = nil
        case .data: dataTold = ""
        case .upload: uploadsTold = []
        }
    }
}

/// Which tunnel carries the internet traffic, without the rest of what the Network page reads.
final class TunnelWatch: Tool {
    var onRead: ((_ tunnel: String?, _ online: Bool) -> Void)?
    private var device = "", name = ""
    override func refresh() {
        let device = device, name = name
        load({ () -> (device: String, name: String, online: Bool) in
            let used = Network.links().filter { $0.state == .defaultRoute }
            guard let t = used.first(where: \.isTunnel) else { return ("", "", !used.isEmpty) }
            // Finding the owner takes several programs, so only for a new tunnel.
            if t.id == device, name != device { return (device, name, true) }
            return (t.id, TunnelOwners.load().names[t.id] ?? t.name, true)
        }) { r in
            self.device = r.device; self.name = r.name
            self.onRead?(r.device.isEmpty ? nil : r.name, r.online)
        }
    }
}

final class AlertsModel: ObservableObject {
    @Published private(set) var on = Set((Sample.defaults?.stringArray(forKey: "alerts") ?? []).compactMap(Warning.init))
    @Published var message: String?
    private var rules = AlertRules()
    private let tunnel = TunnelWatch()

    init() {
        guard !Sample.enabled else { return }
        // A disk can stay full for weeks. Don't tell it again at every start.
        rules.fullDisks = Set(UserDefaults.standard.stringArray(forKey: "alertedDisks") ?? [])
        rules.dataTold = UserDefaults.standard.string(forKey: "alertedData") ?? ""
        rules.uploadsTold = Set(UserDefaults.standard.stringArray(forKey: "alertedUploads") ?? [])
        tunnel.onRead = { [weak self] name, online in
            guard let self, self.on.contains(.tunnel), let n = self.rules.route(tunnel: name, online: online) else { return }
            Notify.send(n)
        }
    }

    func set(_ w: Warning, _ value: Bool) {
        rules.reset(w)
        if value { on.insert(w); Notify.ask { self.message = $0 } } else { on.remove(w) }
        UserDefaults.standard.set(on.map(\.rawValue).sorted(), forKey: "alerts")
    }

    /// Called every second. Reads what the chosen alerts need, and looks at the latest figures.
    func check(_ h: Hub) {
        guard Notify.enabled else { return }
        if on.contains(.battery) {
            h.battery.refresh(every: 30)
            if let b = h.battery.state, let n = rules.battery(b) { Notify.send(n) }
        }
        if on.contains(.disk) {
            let before = rules.fullDisks
            rules.disks(h.storage.volumes).forEach(Notify.send)
            if rules.fullDisks != before { UserDefaults.standard.set(rules.fullDisks.sorted(), forKey: "alertedDisks") }
        }
        if on.contains(.data), let d = h.history.days.last, let n = rules.data(d) {
            Notify.send(n)
            UserDefaults.standard.set(rules.dataTold, forKey: "alertedData")
        }
        if on.contains(.upload), let u = h.usage.thisHour {
            let new = rules.uploads(u.apps, day: u.day)
            new.forEach(Notify.send)
            if !new.isEmpty { UserDefaults.standard.set(rules.uploadsTold.sorted(), forKey: "alertedUploads") }
        }
        if on.contains(.tunnel) { tunnel.refresh(every: 5) }
        if on.contains(.port) {
            h.ports.refresh(every: 30)
            if h.ports.loaded, let n = rules.ports(h.ports.list) { Notify.send(n) }
        }
        if on.contains(.container) {
            h.containers.refresh(every: 30)
            let c = h.containers
            if c.loaded, !c.readFailed {
                rules.containers(c.list, machineOff: c.machine?.running == false, byUser: c.stoppedByUser).forEach(Notify.send)
            }
        }
    }
}
