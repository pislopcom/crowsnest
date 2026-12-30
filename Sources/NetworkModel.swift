import AppKit

enum BarStyle: String, CaseIterable {
    case speed = "Speed", compact = "Compact", icon = "Icon"
}

final class NetworkModel: ObservableObject {
    static let window = 120
    @Published var history: [Rate] = []       // up to `window` seconds, newest last
    @Published var total = Counters()
    @Published var links: [Link] = []
    @Published var owners = TunnelOwners()
    @Published var apps: [AppUsage]?
    @Published var publicIP: String?
    @Published var publicIPBusy = false
    @Published var bits = Sample.defaults?.bool(forKey: "bits") ?? false {
        didSet { save(bits, "bits"); onTick?() }
    }

    @Published var barStyle = BarStyle(rawValue: Sample.defaults?.string(forKey: "barStyle") ?? "") ?? .compact {
        didSet { save(barStyle.rawValue, "barStyle"); onTick?() }
    }
    /// Whether the data use log also says which apps it was.
    @Published var recordApps = Sample.defaults?.object(forKey: "recordApps") as? Bool ?? true {
        didSet { save(recordApps, "recordApps") }
    }
    var countsTwice = false         // macOS counts Mullvad's downloads twice on its tunnel; see UsageModel
    var savesSettings = true
    private func save(_ v: Any, _ key: String) { if savesSettings { UserDefaults.standard.set(v, forKey: key) } }
    var onTick: (() -> Void)?
    var rate: Rate { history.last ?? Rate() }
    var tunnels: [Link] { named.filter(\.isTunnel) + owners.offline }
    var addressed: [Link] { named.filter { !$0.v4.isEmpty || !$0.v6.isEmpty } }

    private var named: [Link] {
        links.map { var l = $0; l.name = owners.names[l.id] ?? l.name; l.detail = owners.details[l.id]; return l }
    }
    /// Mullvad already knows the public address while it carries the traffic.
    var mullvadIP: String? {
        links.contains { $0.id == owners.mullvadDevice && $0.state == .defaultRoute } ? owners.mullvadIP : nil
    }

    private var last = Sample.enabled ? [:] : Network.counters()
    private var lastTime = now()
    private var timer: Timer?
    private var open = false
    private var session = 0
    private var route = ""
    private let queue = DispatchQueue(label: "apps")
    private let sampler = AppSampler()
    private var showApps = false, sampling = false, wasSampling = false
    private var sampled = -1e9
    private var smooth: [String: Rate] = [:]
    // Not in the log yet:
    private var usedLinks: [String: Counters] = [:]
    private var usedApps: [AppLink: Counters] = [:]

    func start() {
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
        links = Network.links()
    }

    func tick() {
        let c = Network.counters(), t = now(), dt = max(t - lastTime, 0.1)
        var rates: [String: Rate] = [:], sum = Rate()
        for (dev, v) in c {
            guard let o = last[dev] else { continue }
            let rx = Network.delta(v.rx, o.rx), tx = Network.delta(v.tx, o.tx)
            if !dev.hasPrefix("lo") { usedLinks[dev, default: Counters()].add(Counters(rx: rx, tx: tx)) }
            let share: Double = countsTwice && owners.names[dev] == "Mullvad" ? 0.5 : 1
            let r = Rate(down: Double(rx) * share / dt, up: Double(tx) / dt)
            rates[dev] = r
            if Network.isPhysical(dev) {
                sum.down += r.down; sum.up += r.up
                total.rx += rx; total.tx += tx
            }
        }
        last = c; lastTime = t
        history.append(sum)
        if history.count > NetworkModel.window { history.removeFirst() }
        if open { refreshLinks(rates) }
        sampleApps()
        onTick?()
    }

    /// Every 2 seconds while the Network page shows the apps, every 10 for the log.
    private func sampleApps() {
        let needed = showApps || recordApps
        defer { wasSampling = needed }
        guard needed, !sampling else { return }
        let fresh = !wasSampling         // don't count what happened while nobody was looking
        guard fresh || now() - sampled >= (showApps ? (apps == nil ? 1 : 2) : 10) else { return }
        sampled = now(); sampling = true
        queue.async { [weak self] in
            guard let self else { return }
            if fresh { self.sampler.reset() }
            let s = self.sampler.sample()
            DispatchQueue.main.async {
                self.sampling = false
                guard let s else { return }
                if self.recordApps { for (k, c) in s.used { self.usedApps[k, default: Counters()].add(c) } }
                if self.showApps { self.showRates(s.used, s.seconds) }
            }
        }
    }

    private func showRates(_ used: [AppLink: Counters], _ seconds: Double) {
        var rates: [String: Rate] = [:]
        for (k, c) in used {
            rates[k.app, default: Rate()].down += Double(c.rx) / seconds
            rates[k.app, default: Rate()].up += Double(c.tx) / seconds
        }
        for app in smooth.keys where rates[app] == nil { rates[app] = Rate() }      // fades out
        smooth = rates.reduce(into: [:]) { out, e in
            let s = smooth[e.key] ?? e.value
            out[e.key] = Rate(down: (s.down + e.value.down) / 2, up: (s.up + e.value.up) / 2)
        }.filter { $0.value.down + $0.value.up >= 100 }
        apps = smooth.map { AppUsage(name: $0.key, rate: $0.value) }.sorted { $0.rate.down + $0.rate.up > $1.rate.down + $1.rate.up }
    }

    /// Hands over what was counted since the last call.
    func takeUsed() -> ([String: Counters], [AppLink: Counters]) {
        defer { usedLinks = [:]; usedApps = [:] }
        return (usedLinks, usedApps)
    }
    func putBack(_ links: [String: Counters], _ apps: [AppLink: Counters]) {
        for (k, c) in links { usedLinks[k, default: Counters()].add(c) }
        for (k, c) in apps { usedApps[k, default: Counters()].add(c) }
    }

    private func refreshLinks(_ rates: [String: Rate]) {
        links = Network.links().map { var l = $0; l.rate = rates[l.id] ?? Rate(); return l }
        // A public address is only right for the route it was looked up on.
        let r = currentRoute()
        if r != route { route = r; publicIP = nil }
    }

    private func currentRoute() -> String {
        links.filter { $0.state == .defaultRoute }.map { "\($0.id)\($0.v4)\($0.v6)" }.joined()
    }

    /// VPN lookups run only while something shows them, per-app ones only on the Network page.
    func setOpen(_ value: Bool, apps withApps: Bool = false) {
        open = value
        showApps = value && withApps
        session += 1
        guard value else { return }
        apps = nil; smooth = [:]
        refreshLinks([:])
        poll(session)
    }

    private func poll(_ s: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            let o = TunnelOwners.load()
            DispatchQueue.main.async {
                guard self.session == s else { return }
                self.owners = o
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    if self.session == s { self.poll(s) }
                }
            }
        }
    }

    /// Contacts api.ipify.org. Only ever called from a click.
    func lookUpPublicIP() {
        publicIPBusy = true
        route = currentRoute()
        let asked = route
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        let s = URLSession(configuration: cfg)
        s.dataTask(with: URL(string: "https://api.ipify.org")!) { data, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            let ip = ok ? data.map { String(decoding: $0.prefix(64), as: UTF8.self) } : nil
            DispatchQueue.main.async {
                self.publicIPBusy = false
                if self.route == asked { self.publicIP = ip ?? "Lookup failed" }
            }
        }.resume()
        s.finishTasksAndInvalidate()
    }

    func format(_ bytesPerSecond: Double) -> String { NetworkModel.scale(bytesPerSecond, bits: bits) + "/s" }

    /// "3.1K", for the compact menu bar style.
    func short(_ bytesPerSecond: Double) -> String {
        let p = NetworkModel.scale(bytesPerSecond, bits: bits).split(separator: " ")
        return "\(p[0])\(p[1].prefix(1))"
    }

    static func scale(_ bytes: Double, bits: Bool = false) -> String {
        var v = bits ? bytes * 8 : bytes
        let units = bits ? ["b", "kb", "Mb", "Gb", "Tb"] : ["B", "KB", "MB", "GB", "TB"]
        var i = 0
        while v >= 999.5, i < units.count - 1 { v /= 1000; i += 1 }
        return String(format: i == 0 || v >= 99.95 ? "%.0f %@" : "%.1f %@", v, units[i])
    }
}
