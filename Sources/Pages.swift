import SwiftUI

// MARK: Shared pieces

struct Note: View {
    var text: String
    init(_ t: String) { text = t }
    var body: some View { Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

/// Why Rex didn't show something
struct RexNote: View {
    @ObservedObject var m: Tool
    var body: some View {
        if let s = m.rexMessage {
            HStack {
                Note(s)
                Button("Open Rex") { m.rex { Rex.openApp() } }
            }
        }
    }
}

struct Dot: View {
    var on: Bool
    var body: some View {
        Image(systemName: on ? "circle.fill" : "circle").font(.system(size: 8)).foregroundStyle(on ? Color.good : Color.secondary).frame(width: 14)
    }
}

/// Dot, title and detail on the left, anything on the right.
struct Line<Right: View>: View {
    var on: Bool?
    var title: String, detail: String
    @ViewBuilder var right: Right
    var body: some View {
        HStack(spacing: 8) {
            if let on { Dot(on: on) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1).truncationMode(.middle)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            Spacer(minLength: 12)
            right
        }
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) { VStack { Divider() } }      // the stack keeps it horizontal
    }
}

struct Figure: View {
    var label: String, value: String, detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }.frame(minWidth: 130, alignment: .leading)
    }
}

// MARK: Pages

struct BatteryPage: View {
    @ObservedObject var m: BatteryModel
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let b = m.state {
                HStack(alignment: .top, spacing: 24) {
                    Figure(label: "Charge", value: "\(b.percent)%", detail: BatteryPage.time(b))
                    Figure(label: b.watts >= 0 ? "Charging with" : "Using", value: String(format: "%.1f W", abs(b.watts)), detail: b.plugged ? "Plugged in" : "On battery")
                    if let h = b.health {
                        Figure(label: "Health", value: "\(Int((h * 100).rounded()))%",
                               detail: "\(b.cycles)\(b.designCycles > 0 ? " of \(b.designCycles)" : "") cycles")
                    }
                }
                Bar(share: Double(b.percent) / 100, color: b.percent <= 20 && !b.plugged ? .red : .used, height: 6)
                if b.designCycles > 0, b.cycles >= b.designCycles * 9 / 10 {
                    Note("Apple designed this battery for \(b.designCycles) charge cycles. It keeps working after that, but holds less and less.")
                }
            } else if m.loaded { Note("This Mac has no battery.") }
            VStack(alignment: .leading, spacing: 0) {
                Text("Using the most energy").font(.headline).padding(.bottom, 4)
                if m.users.isEmpty { Note("Measuring…") }
                ForEach(m.users.prefix(12)) { u in
                    Line(on: nil, title: u.name, detail: "") {
                        Bar(share: u.impact / max(m.users[0].impact, 1), color: .used, height: 4).frame(width: 160)
                        Text(String(format: "%.0f", u.impact)).monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
                    }
                }
                Note("Relative energy impact, as in Activity Monitor. It is not in watts.").font(.caption).padding(.top, 6)
            }
        }
    }
    static func time(_ b: BatteryState) -> String {
        guard let m = b.minutes else { return b.plugged ? (b.charging ? "Charging" : "Not charging") : "Working out the time left" }
        return b.charging ? "\(duration(m)) until full" : "\(duration(m)) left"
    }
}

struct AwakePage: View {
    @ObservedObject var m: AwakeModel
    @ObservedObject var agents: AgentsModel
    var hub: Hub
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Dot(on: m.isOn)
                Text(AwakePage.status(m)).font(.title3.weight(.semibold))
                Spacer()
                if m.isOn { Button("Turn off") { m.turnOff() } }
            }
            if let s = m.message { Note(s) }
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Stay awake whenever an agent is working", isOn: $m.auto)
                Note(m.paused ? "Paused, because you turned it off. It works again once the agents are done."
                     : "Normal sleep returns when they are done. A command that an agent left running counts for up to an hour.")
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Stay awake for").font(.headline)
                HStack { ForEach([30, 60, 120, 240, 480], id: \.self) { n in Button(duration(n)) { start(.date(Date().addingTimeInterval(Double(n) * 60))) } } }
            }
            let working = agents.list.filter { $0.busy || $0.command }
            if !working.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Or until an agent finishes").font(.headline)
                    ForEach(working) { a in
                        Line(on: true, title: a.name, detail: a.tool) { Button("Stay awake") { start(.agent(a.id, a.name)) } }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("With the lid closed").font(.headline)
                if m.helperReady {
                    Toggle("Also stay awake with the lid closed", isOn: Binding(get: { m.lid }, set: { m.setLid($0) }))
                    Note("Keep the Mac on a hard surface, never in a bag.")
                    Button("Remove helper…") { m.removeHelper() }
                } else {
                    Note("macOS sleeps when the lid closes. Changing that needs a small helper and your password, once.")
                    Button("Install helper…") { m.installHelper() }
                }
                if m.outsideLid { Note("A Terminal command or another program turned sleep off, even with the lid closed. To undo it: sudo pmset -a disablesleep 0") }
            }
            Note("Turns off by itself when the battery reaches \(AwakeModel.lowBattery)% or the Mac gets too hot.")
        }
    }
    func start(_ u: AwakeModel.Until) { m.start(u, battery: hub.battery.state) }
    static func status(_ m: AwakeModel) -> String {
        switch m.until {
        case nil: return m.outsideLid ? "Sleep is turned off outside Crowsnest" : "Normal sleep"
        case .date(let d): return "Awake until \(d.formatted(date: .omitted, time: .shortened))\(m.lid ? ", lid closed too" : "")"
        case .working: return "Awake while an agent works\(m.lid ? ", lid closed too" : "")"
        case .agent(_, let n): return "Awake until “\(n)” finishes\(m.lid ? ", lid closed too" : "")"
        }
    }
}

struct AgentsPage: View {
    @ObservedObject var m: AgentsModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("Notify me when an agent finishes its turn", isOn: $m.notify)
            if let s = m.message { Note(s) }
            RexNote(m: m)
            VStack(spacing: 0) {
                if m.loaded && m.list.isEmpty { Note("No agent sessions.") }
                ForEach(m.list) { a in
                    Line(on: a.busy, title: a.name, detail: "\(a.tool) · \(tilde(a.folder))") {
                        Text(a.busy ? "Working" : a.command ? "Command still running" : a.isOpen ? "Waiting for you" : "Finished").font(.callout)
                        Text(ago(a.since)).font(.callout).foregroundStyle(.secondary).monospacedDigit().frame(width: 90, alignment: .trailing)
                        // Keeps its space, so the columns line up.
                        Button("Show in Rex") { if let p = a.pane { m.show(p) } }
                            .opacity(a.pane == nil ? 0 : 1).disabled(a.pane == nil).accessibilityHidden(a.pane == nil)
                    }
                }
            }
            Note("Claude Code sessions that are open now, and Codex sessions used in the last 12 hours. Codex doesn’t say whether a finished session is still open.")
        }
    }
}

struct ProjectsPage: View {
    @ObservedObject var m: ProjectsModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    if m.folders.isEmpty { Note("Click “Add folder…” to choose a project or a folder that holds projects.") }
                    ForEach(m.folders, id: \.self) { f in
                        HStack(spacing: 6) {
                            Note(tilde(f) + (m.loaded ? " · \(m.count(in: f)) git project\(m.count(in: f) == 1 ? "" : "s")" : ""))
                            openButtons(f, tilde(f))
                            Button { m.remove(f) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).help("Remove from this list. The folder itself is kept.")
                                .accessibilityLabel("Remove \(tilde(f)) from this list")
                        }
                    }
                }
                Spacer()
                Button("Add folder…") { m.add() }
            }
            Picker("Shell for new Rex sessions", selection: $m.shell) {
                Text("Login shell").tag("")
                ForEach(ProjectsModel.shells + (m.shell.isEmpty || ProjectsModel.shells.contains(m.shell) ? [] : [m.shell]), id: \.self) {
                    Text("\(($0 as NSString).lastPathComponent) (\($0))").tag($0)
                }
            }.fixedSize()
            RexNote(m: m)
            VStack(spacing: 0) {
                ForEach(m.list) { p in
                    Line(on: nil, title: p.name, detail: ((m.folders.count > 1 ? [tilde((p.path as NSString).deletingLastPathComponent)] : []) + [p.branch]
                        + (p.lastCommit.map { ["last commit \(ago($0))"] } ?? [])).joined(separator: " · ")) {
                        if p.isLoose { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityLabel("Unfinished") }
                        Text(p.problems).font(.callout).foregroundStyle(p.isLoose ? .primary : .secondary)
                        openButtons(p.path, p.name)
                    }
                }
            }
            Note("Unpushed counts compare with the last fetch. Nothing is downloaded.")
        }
    }
    @ViewBuilder func openButtons(_ path: String, _ name: String) -> some View {
        Button { m.openInRex(path) } label: { Image(systemName: "terminal") }
            .buttonStyle(.borderless).help("Open in Rex").accessibilityLabel("Open \(name) in Rex")
        Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: { Image(systemName: "folder") }
            .buttonStyle(.borderless).help("Open in Finder").accessibilityLabel("Open \(name) in Finder")
    }
}

struct ContainersPage: View {
    @ObservedObject var m: ContainersModel
    var hub: Hub
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !m.installed { Note("Neither Colima nor Docker is installed.") }
            if let v = m.machine {
                Line(on: v.running, title: "Colima \(v.running ? "is running" : "is stopped")", detail: v.detail) {
                    if v.running {
                        Button("Stop…") {
                            hub.question = Question(title: "Stop Colima?", text: m.active == 0 ? "No containers are running."
                                : "This also stops \(m.active) running container\(m.active == 1 ? "" : "s"). Containers and images are kept.", button: "Stop") { m.setMachine(running: false) }
                        }
                    } else { Button("Start") { m.setMachine(running: true) } }
                }.disabled(m.working != nil)
            }
            if let w = m.working { HStack { ProgressView().controlSize(.small); Note(w) } }
            if let s = m.message { Note(s) }
            VStack(spacing: 0) {
                if m.loaded && m.list.isEmpty && m.machine?.running != false && m.installed { Note("No containers.") }
                ForEach(m.list) { c in
                    Line(on: c.running, title: c.name, detail: [c.group, c.image, c.status].filter { !$0.isEmpty }.joined(separator: " · ")) {
                        if let u = c.usage { Text(u).font(.callout).foregroundStyle(.secondary).monospacedDigit() }
                        Button(c.running ? "Stop" : "Start") { m.set(c, running: !c.running) }.disabled(m.working != nil)
                    }
                }
            }
        }
    }
}

struct PortsPage: View {
    @ObservedObject var m: PortsModel
    @ObservedObject var containers: ContainersModel
    var hub: Hub
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let s = m.message { Note(s) }
            VStack(spacing: 0) {
                if m.loaded && m.list.isEmpty { Note("Nothing is listening.") }
                ForEach(m.list) { l in
                    let c = l.isColima ? containers.list.first { $0.running && $0.hostPorts.contains(l.port) } : nil
                    HStack(spacing: 0) {
                        Text(String(l.port)).monospacedDigit().fontWeight(.semibold).frame(width: 64, alignment: .leading)
                        Line(on: nil, title: c?.name ?? l.name, detail: c != nil ? "Container" : l.isColima ? "Colima" : l.folder == "/" ? "" : tilde(l.folder)) {
                            Text(l.open ? "Open to your network" : "This Mac only").font(.callout).foregroundStyle(l.open ? .primary : .secondary)
                            Button("Open") { NSWorkspace.shared.open(URL(string: "http://localhost:\(l.port)")!) }
                            // Colima's ports belong to its tunnel: stopping that would cut off every container.
                            Button("Stop…") {
                                hub.question = Question(title: "Stop \(l.name)?", text: "It is using port \(l.port) (process \(l.pid)). Unsaved work in it may be lost.", button: "Stop") { m.stop(l) }
                            }.disabled(l.isColima).help(l.isColima ? "Stop the container instead" : "Ask the program to quit")
                        }
                    }
                }
            }
            Note("Shows only your own programs. macOS hides the ones that run as other users. A firewall can still block a port that is open to your network.")
        }
    }
}

// MARK: Overview

struct Card: View {
    var page: Page, value: String, detail: String
    var warn = false
    var hub: Hub
    var body: some View {
        Button { hub.openWindow?(page) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: page.icon).frame(width: 18)
                    Text(page.rawValue)
                    Spacer()
                    if warn { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityLabel("Needs attention") }
                }.font(.callout).foregroundStyle(.secondary)
                Text(value).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).truncationMode(.middle)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct OverviewPage: View {
    var hub: Hub
    @ObservedObject var network: NetworkModel
    @ObservedObject var storage: StorageModel
    @ObservedObject var battery: BatteryModel
    @ObservedObject var awake: AwakeModel
    @ObservedObject var agents: AgentsModel
    @ObservedObject var projects: ProjectsModel
    @ObservedObject var containers: ContainersModel
    @ObservedObject var ports: PortsModel
    @ObservedObject var processor: ProcessorModel
    init(hub h: Hub) {
        processor = h.processor
        hub = h; network = h.network; storage = h.storage; battery = h.battery; awake = h.awake
        agents = h.agents; projects = h.projects; containers = h.containers; ports = h.ports
    }
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 12)], spacing: 12) {
            Card(page: .network, value: "↓ \(network.format(network.rate.down))  ↑ \(network.format(network.rate.up))", detail: tunnel, hub: hub)
            Card(page: .processor, value: "\(processor.load.map(ProcessorModel.percent) ?? "…") · \(ProcessorModel.size(processor.memory.used))",
                 detail: "Memory pressure is \(processor.memory.words.lowercased())", warn: processor.memory.isTight, hub: hub)
            if let v = storage.startup {
                Card(page: .storage, value: "\(StorageModel.size(Double(v.free))) free", detail: "\(Int((v.used * 100).rounded()))% used of \(StorageModel.size(Double(v.total)))", warn: v.isLow, hub: hub)
            }
            if let b = battery.state {
                Card(page: .battery, value: "\(b.percent)%", detail: "\(BatteryPage.time(b)), \(String(format: "%.1f W", abs(b.watts)))", warn: b.percent <= 20 && !b.plugged, hub: hub)
            }
            Card(page: .awake, value: awake.isOn ? "Awake" : awake.outsideLid ? "Sleep is off" : "Normal sleep", detail: awake.isOn ? AwakePage.status(awake) : awake.outsideLid ? "Turned off outside Crowsnest" : "Sleeps when idle", warn: !awake.isOn && awake.outsideLid, hub: hub)
            Card(page: .agents, value: agents.loaded ? "\(agents.busy) working" : "…", detail: "\(agents.waiting) waiting for you", hub: hub)
            Card(page: .projects, value: projects.folders.isEmpty ? "No folders" : !projects.loaded ? "…" :
                 projects.unread > 0 ? "\(projects.unread) not inspected" : projects.loose == 0 ? "All tidy" : "\(projects.loose) with loose ends",
                 detail: projects.folders.isEmpty ? "Choose Add folder… in Projects" : projects.unread > 0 ? "\(projects.loose) with loose ends" :
                 "\(projects.list.filter { !$0.hasRemote }.count) of \(projects.list.count) only on this Mac",
                 warn: projects.loose > 0 || projects.unread > 0, hub: hub)
            Card(page: .containers, value: containers.loaded ? "\(containers.active) running" : "…",
                 detail: containers.machine.map { $0.running ? "Colima is running" : "Colima is stopped" } ?? (containers.installed ? "Docker" : "Not installed"), hub: hub)
            Card(page: .ports, value: ports.loaded ? "\(Set(ports.list.map(\.port)).count) in use" : "…", detail: "\(Set(ports.list.filter(\.open).map(\.port)).count) open to your network", hub: hub)
        }
    }
    var tunnel: String {
        guard let t = network.tunnels.first(where: { $0.state == .defaultRoute }) else { return "No tunnel in use" }
        let device = t.device.map { $0 == t.name ? "" : " \($0)" } ?? ""
        return "Through \(t.name)\(device)\(t.detail.map { " · " + $0.components(separatedBy: " · ")[0] } ?? "")"
    }
}

// MARK: Window and menu bar panel

struct PageView: View {
    @ObservedObject var hub: Hub
    var page: Page
    var body: some View {
        switch page {
        case .overview: OverviewPage(hub: hub)
        case .network: NetworkPage(m: hub.network)
        case .processor: ProcessorPage(m: hub.processor)
        case .usage: UsagePage(m: hub.usage, network: hub.network, hub: hub)
        case .history: HistoryPage(m: hub.history, hub: hub)
        case .storage: StoragePage(m: hub.storage)
        case .battery: BatteryPage(m: hub.battery)
        case .awake: AwakePage(m: hub.awake, agents: hub.agents, hub: hub)
        case .agents: AgentsPage(m: hub.agents)
        case .projects: ProjectsPage(m: hub.projects)
        case .containers: ContainersPage(m: hub.containers, hub: hub)
        case .ports: PortsPage(m: hub.ports, containers: hub.containers, hub: hub)
        }
    }
}

struct WindowView: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var hub: Hub
    var body: some View {
        NavigationSplitView {
            // Offscreen, AppKit draws the selected sidebar row as a solid black rectangle.
            List(Page.allCases, selection: Sample.enabled ? .constant(nil) : $hub.page) { p in
                let label = Label(p.rawValue, systemImage: p.icon).tag(p)
                if Sample.enabled {
                    label.foregroundStyle(scheme == .dark ? Color.white : .black)
                        .listRowBackground(p == hub.page ? Color.blue.opacity(0.2) : Color.clear)
                } else { label }
            }
            .navigationSplitViewColumnWidth(min: 195, ideal: 200, max: 260)
        } detail: {
            let p = hub.page ?? .overview
            ScrollView { PageView(hub: hub, page: p).glassButtons().padding(20).frame(maxWidth: 820, alignment: .leading).frame(maxWidth: .infinity) }
                .glassBackdrop()
                .id(p)
                .navigationTitle(p.rawValue)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button { hub.refreshPage() } label: {
                            if hub.refreshing { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                        }.disabled(hub.refreshing).help("Refresh (⌘R)").accessibilityLabel("Refresh")
                    }
                }
        }
        .frame(minWidth: 760, minHeight: 480)
        .alert(hub.question?.title ?? "", isPresented: Binding(get: { hub.question != nil }, set: { if !$0 { hub.question = nil } }), presenting: hub.question) { q in
            Button(q.button, role: .destructive) { q.action() }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.text) }
    }
}

enum SettingsTab: String, CaseIterable { case bar = "Menu bar", alerts = "Alerts", general = "General" }
final class SettingsChoice: ObservableObject { @Published var tab = SettingsTab.bar }

struct SettingsView: View {
    var hub: Hub
    @StateObject var choice = SettingsChoice()
    var body: some View {
        VStack(spacing: 8) {
            Picker("", selection: $choice.tab) { ForEach(SettingsTab.allCases, id: \.self) { Text($0.rawValue) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            switch choice.tab {
            case .bar: BarSettings(hub: hub, network: hub.network)
            case .alerts: AlertSettings(m: hub.alerts, agents: hub.agents)
            case .general: GeneralSettings(hub: hub)
            }
        }.padding(12).frame(width: 440, height: 560, alignment: .top)
    }
}

struct BarSettings: View {
    @ObservedObject var hub: Hub
    @ObservedObject var network: NetworkModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            List {
                ForEach($hub.bar) { $i in
                    HStack(spacing: 8) {
                        Toggle(i.page.rawValue, isOn: $i.on).labelsHidden()
                        Image(systemName: i.page.icon).foregroundStyle(.secondary).frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(i.page.rawValue)
                            Text(i.about).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .padding(.vertical, 2)
                    .accessibilityAction(named: "Move up") { move(i.page, -1) }
                    .accessibilityAction(named: "Move down") { move(i.page, 1) }
                }.onMove { hub.bar.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.bordered).frame(height: 390)
            Note("Drag to change the order. With nothing chosen, the menu bar shows binoculars.")
            Picker("Network speed", selection: $network.barStyle) { ForEach(BarStyle.allCases, id: \.self) { Text($0.rawValue) } }
                .pickerStyle(.segmented).disabled(!hub.bar.contains { $0.page == .network && $0.on })
            Spacer(minLength: 0)
        }.padding(12)
    }
    func move(_ p: Page, _ by: Int) {
        guard let i = hub.bar.firstIndex(where: { $0.page == p }), hub.bar.indices.contains(i + by) else { return }
        hub.bar.swapAt(i, i + by)
    }
}

struct AlertSettings: View {
    @ObservedObject var m: AlertsModel
    @ObservedObject var agents: AgentsModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Notify me when").font(.headline)
            ForEach(Warning.allCases) { w in row(w.title, w.about, Binding(get: { m.on.contains(w) }, set: { m.set(w, $0) })) }
            row("An agent finishes its turn", "Claude Code and Codex", $agents.notify)
            if let s = m.message ?? agents.message { Note(s) }
            Note("Click a notification to open its page.")
            Spacer(minLength: 0)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
    }
    func row(_ title: String, _ about: String, _ on: Binding<Bool>) -> some View {
        Toggle(isOn: on) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(about).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct GlassToggle: View {
    @AppStorage(Glass.key) var glass = false
    var body: some View {
        Toggle("Liquid Glass", isOn: $glass).help("Glass cards and buttons, and a see-through main window")
    }
}

struct GeneralSettings: View {
    @ObservedObject var hub: Hub
    @ObservedObject var network: NetworkModel
    init(hub h: Hub) { hub = h; network = h.network }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Open at login", isOn: Binding(get: { hub.launchAtLogin }, set: { hub.launchAtLogin = $0 }))
            if let e = hub.loginError { Note(e) }
            Toggle("Show network speed in bits", isOn: $network.bits)
            Toggle("Record which apps use the network", isOn: $network.recordApps).help("For the Data Use page. Looks at the open connections every 10 seconds")
            if Glass.available {
                if Sample.enabled { Toggle("Liquid Glass", isOn: .constant(false)) } else { GlassToggle() }
            }
            Spacer(minLength: 0)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The small panel under the menu bar icon.
struct MiniView: View {
    var hub: Hub
    @ObservedObject var network: NetworkModel
    @ObservedObject var storage: StorageModel
    @ObservedObject var battery: BatteryModel
    @ObservedObject var awake: AwakeModel
    @ObservedObject var agents: AgentsModel
    @ObservedObject var processor: ProcessorModel
    init(hub h: Hub) { processor = h.processor; hub = h; network = h.network; storage = h.storage; battery = h.battery; awake = h.awake; agents = h.agents }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                speed("arrow.down", .down, network.rate.down, "Download")
                Spacer()
                speed("arrow.up", .up, network.rate.up, "Upload")
            }
            ChartView(m: network, height: 32, caption: false)
            VStack(spacing: 0) {
                let t = network.tunnels.first { $0.state == .defaultRoute }
                row(.network, t?.name ?? "No tunnel", sub: t?.device, network.addressed.filter { NetworkModel.isPhysical($0) }.map { "\($0.name) \($0.device ?? "")" }.first ?? "Offline")
                row(.processor, "Processor", (processor.load.map(ProcessorModel.percent) ?? "…") + ", " + ProcessorModel.size(processor.memory.used))
                if let v = storage.startup { row(.storage, "Storage", "\(StorageModel.size(Double(v.free))) free") }
                if let b = battery.state { row(.battery, "Battery", "\(b.percent)%" + (b.minutes.map { ", \(duration($0))" } ?? "")) }
                row(.agents, "Agents", "\(agents.busy) working, \(agents.waiting) waiting")
                row(.awake, "Sleep", awake.isOn ? "Staying awake" : awake.outsideLid ? "Turned off elsewhere" : "Normal")
            }
            HStack {
                Button("Open Crowsnest") { hub.openWindow?(.overview) }
                Spacer()
                Button("Settings…") { hub.openSettings?() }
                Button("Quit") { NSApp.terminate(nil) }
            }.controlSize(.small).glassButtons()
        }
        .padding(12).frame(width: 260).fixedSize(horizontal: false, vertical: true)
    }
    func row(_ p: Page, _ title: String, sub: String? = nil, _ value: String) -> some View {
        Button { hub.openWindow?(p) } label: {
            HStack(spacing: 6) {
                Image(systemName: p.icon).foregroundStyle(.secondary).frame(width: 18)
                Text(title)
                if let sub, sub != title { Text(sub).foregroundStyle(.secondary) }
                Spacer()
                Text(value).foregroundStyle(.secondary).monospacedDigit()
            }.font(.callout).lineLimit(1).frame(height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    func speed(_ icon: String, _ color: Color, _ v: Double, _ label: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).foregroundStyle(color).font(.caption.bold())
            Text(network.format(v)).font(.callout.weight(.semibold)).monospacedDigit()
        }.accessibilityElement(children: .ignore).accessibilityLabel("\(label) \(network.format(v))")
    }
}
extension NetworkModel { static func isPhysical(_ l: Link) -> Bool { Network.isPhysical(l.id) } }
