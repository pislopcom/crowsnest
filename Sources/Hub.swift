import AppKit
import ServiceManagement

enum Page: String, CaseIterable, Identifiable {
    case overview = "Overview", network = "Network", processor = "Processor & Memory", storage = "Storage", battery = "Battery", awake = "Stay Awake"
    case agents = "Agents", projects = "Projects", containers = "Containers", ports = "Ports", usage = "Data Use", history = "History"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .network: return "arrow.up.arrow.down"
        case .processor: return "cpu"
        case .storage: return "internaldrive"
        case .battery: return "battery.75percent"
        case .awake: return "moon.zzz"
        case .agents: return "sparkles"
        case .projects: return "folder"
        case .containers: return "shippingbox"
        case .ports: return "point.3.connected.trianglepath.dotted"
        case .usage: return "chart.bar.xaxis"
        case .history: return "calendar"
        }
    }
}

struct Question { var title: String, text: String, button: String; var action: () -> Void }

/// Owns every tool, and reads each one only while something on screen needs it.
final class Hub: ObservableObject {
    let network = NetworkModel(), storage = StorageModel(), battery = BatteryModel(), awake = AwakeModel()
    let agents = AgentsModel(), projects = ProjectsModel(), containers = ContainersModel(), ports = PortsModel()
    let processor = ProcessorModel(), alerts = AlertsModel(), usage = UsageModel()
    let history = Sample.enabled ? HistoryModel(sample: Sample.days) : HistoryModel()
    let limits = LimitsModel()
    @Published var page: Page? = .overview { didSet { if page != oldValue { showing() } } }
    @Published var question: Question?
    @Published private(set) var refreshing = false
    @Published var loginError: String?
    var windowOpen = false { didSet { if windowOpen != oldValue { showing() } } }
    var popoverOpen = false { didSet { if popoverOpen != oldValue { showing() } } }
    var limitsOpen = false { didSet { if limitsOpen != oldValue { showing() } } }
    var openWindow: ((Page) -> Void)?
    var openSettings: (() -> Void)?
    /// What the menu bar shows, in order.
    @Published var bar = BarItem.parse(Sample.defaults?.stringArray(forKey: "menuBar")) {
        didSet {
            if savesBar { UserDefaults.standard.set(BarItem.save(bar), forKey: "menuBar") }
            tick(); barChanged?()
        }
    }
    var savesBar = true
    var barChanged: (() -> Void)?
    private var timer: Timer?

    func start() {
        guard !Sample.enabled else { return }
        network.start(); storage.start()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func showing() {
        guard !Sample.enabled else { return }
        let on = windowOpen && page == .network
        network.setOpen(windowOpen || popoverOpen, apps: on)
        tick()
    }

    func tick() {
        guard !Sample.enabled else { return }
        processor.tick()
        if limitsOpen { limits.refresh(every: 60) }
        func show(_ p: Page) -> Bool { windowOpen && page == p }
        let all = show(.overview)
        if all || popoverOpen || show(.battery) || awake.isOn { battery.refresh(every: 5) }
        if show(.battery) { battery.refreshUsers() }
        if show(.processor) { processor.refresh(every: 3) }
        if all || popoverOpen || show(.agents) || show(.awake) || awake.isOn || agents.notify { agents.refresh(every: 3) } else if awake.auto { agents.refresh(every: 5) }
        if all || show(.awake) || popoverOpen { awake.refresh(every: 3) }
        if show(.containers) { containers.refresh(every: 3); containers.measure() } else if all { containers.refresh(every: 15) }
        if show(.ports) { ports.refresh(every: 3); containers.refresh(every: 15) } else if all { ports.refresh(every: 15) }
        if show(.projects) { projects.refresh(every: 10) } else if all { projects.refresh(every: 60) }
        // The menu bar is always in view, so what it shows is read less often. Network and storage are read anyway.
        for i in bar where i.on {
            switch i.page {
            case .battery: battery.refresh(every: 15)
            case .awake: awake.refresh(every: 10)
            case .agents: agents.refresh(every: 5)
            case .containers: containers.refresh(every: 30)
            case .ports: ports.refresh(every: 30)
            case .projects: projects.refresh(every: 300)
            case .overview, .network, .processor, .storage, .usage, .history: break
            }
        }
        if awake.auto { battery.refresh(every: 30) }
        awake.follow(battery: battery.state, agents: agents.list)
        awake.check(battery: battery.state, agents: agents.list)
        alerts.check(self)
        history.tick(self)
        usage.tick(self, shown: show(.usage))
    }

    /// Reads the current page again now, instead of when it is next due.
    func refreshPage() {
        guard !Sample.enabled else { return }
        if refreshing { return }
        var tools: [Tool] = []
        switch page ?? .overview {
        case .overview: tools = [battery, awake, agents, projects, containers, ports]; storage.refresh()
        case .network: showing()
        case .processor: tools = [processor]
        case .history: break
        case .usage: usage.read()
        case .storage: storage.refresh()
        case .battery: tools = [battery]; battery.refreshUsers()
        case .awake: tools = [awake, agents, battery]
        case .agents: tools = [agents]
        case .projects: tools = [projects]
        case .containers: tools = [containers]
        case .ports: tools = [ports, containers]
        }
        tools.forEach { $0.refreshNow() }
        refreshing = true
        // Shown for a moment even if the read is instant, so that the click is seen to do something.
        func check() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                if tools.contains(where: \.reading) { check() } else { self?.refreshing = false }
            }
        }
        check()
    }

    var launchAtLogin: Bool {
        get { !Sample.enabled && SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                loginError = nil
            } catch { loginError = error.localizedDescription }
            objectWillChange.send()
        }
    }
}

func duration(_ minutes: Int) -> String {
    minutes < 60 ? "\(minutes) min" : minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
}
func ago(_ d: Date) -> String {
    let m = Int(Sample.date.timeIntervalSince(d) / 60)
    if m < 1 { return "just now" }
    if m < 60 { return "\(m) min ago" }
    if m < 60 * 24 { return "\(m / 60) h ago" }
    return "\(m / 1440) day\(m / 1440 == 1 ? "" : "s") ago"
}
