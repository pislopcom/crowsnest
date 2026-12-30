import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    let hub = Hub()
    let popover = NSPopover(), limits = NSPopover()
    private var active: NSPopover?
    var item: NSStatusItem!
    var window: NSWindow!
    var settings: NSWindow?
    private var clicks: [Any] = [], switched: NSObjectProtocol?

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.mainMenu = menu()
        window = NSWindow(contentViewController: NSHostingController(rootView: WindowView(hub: hub)))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.title = "Crowsnest"
        window.setContentSize(NSSize(width: 900, height: 620))
        window.center()
        window.setFrameAutosaveName("Main")
        window.isReleasedWhenClosed = false
        window.delegate = self

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "Crowsnest"
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        func prepare<V: View>(_ panel: NSPopover, _ view: V) {
            let host = NSHostingController(rootView: view)
            host.sizingOptions = .preferredContentSize
            panel.contentViewController = host
            // Let toggle handle item clicks on mouse up, without an automatic close on mouse down.
            panel.behavior = .applicationDefined
            // Closes at once: a fading panel that is opened again would report its close afterwards.
            panel.animates = false
            panel.delegate = self
        }
        prepare(popover, MiniView(hub: hub))
        prepare(limits, LimitsView(hub: hub))
        hub.openWindow = { [weak self] p in self?.show(p) }
        hub.openSettings = { [weak self] in self?.openSettings() }
        hub.barChanged = { [weak self] in self?.updateTitle() }
        hub.network.onTick = { [weak self] in self?.updateTitle() }
        UNUserNotificationCenter.current().delegate = self
        hub.start()
        _ = hub.launchAtLogin   // macOS opens the copy that last asked for this at login: make that the one in use.
        updateTitle()
        // Opened at login: stay in the menu bar.
        let e = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = e?.eventID == kAEOpenApplication && e?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if atLogin { NSApp.setActivationPolicy(.accessory) } else { show(.overview) }
    }

    func updateTitle() {
        let s = statusBar(hub)
        item.button?.image = s.image
        if item.button?.toolTip != s.text { item.button?.toolTip = s.text }
        item.button?.setAccessibilityLabel("Crowsnest: " + s.text.replacingOccurrences(of: "\n", with: ". "))
    }

    @objc func toggle() {
        guard let b = item.button else { return }
        let event = NSApp.currentEvent
        let usage = event?.type == .rightMouseUp || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)
        let panel = usage ? limits : popover
        if active === panel { panel.performClose(nil); return }
        active?.performClose(nil)
        active = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        guard panel.isShown else { active = nil; return }      // the item can be hidden, by a full menu bar for example
        if usage { hub.limitsOpen = true } else { hub.popoverOpen = true }
        panel.contentViewController?.view.window?.makeKey()
        closeWhenLeft()
    }
    func popoverDidClose(_ n: Notification) {
        guard let panel = n.object as? NSPopover else { return }
        if panel === limits { hub.limitsOpen = false } else { hub.popoverOpen = false }
        // The other panel may already be open.
        if active === panel { active = nil; stopWatching() }
    }

    /// macOS doesn't always make a menu bar app active, so panels are closed here:
    /// by a click anywhere else, a switch to another app, or Escape.
    private func closeWhenLeft() {
        stopWatching()
        let mouse: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        // In other apps. A click on Crowsnest's own menu bar item is left to `toggle`, or it would close and open again.
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mouse, handler: { [weak self] _ in
            guard let self, !self.isOnItem(NSEvent.mouseLocation) else { return }
            self.active?.close()
        }) { clicks.append(m) }
        // In Crowsnest's own windows.
        if let m = NSEvent.addLocalMonitorForEvents(matching: mouse.union(.keyDown), handler: { [weak self] e in
            guard let self, let panel = self.active else { return e }
            if e.type == .keyDown {
                if e.keyCode == 53 { panel.performClose(nil); return nil }
            } else if let w = e.window, w !== panel.contentViewController?.view.window, w !== self.item.button?.window,
                      !self.isOnItem(NSEvent.mouseLocation) { panel.close() }
            return e
        }) { clicks.append(m) }
        switched = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication != .current { self?.active?.close() }
        }
    }
    private func stopWatching() {
        clicks.forEach(NSEvent.removeMonitor); clicks = []
        if let switched { NSWorkspace.shared.notificationCenter.removeObserver(switched) }
        switched = nil
    }
    private func isOnItem(_ p: NSPoint) -> Bool {
        guard let b = item.button, let w = b.window else { return false }
        return w.convertToScreen(b.convert(b.bounds, to: nil)).contains(p)
    }

    func show(_ p: Page) {
        popover.performClose(nil); limits.performClose(nil)
        hub.page = p
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        hub.windowOpen = true
    }
    /// Nothing is measured for a window that can't be seen.
    func windowDidChangeOcclusionState(_ n: Notification) {
        if n.object as? NSWindow === window { hub.windowOpen = window.occlusionState.contains(.visible) }
    }
    /// Closing the window leaves Crowsnest in the menu bar only.
    func windowWillClose(_ n: Notification) {
        guard n.object as? NSWindow === window else { return }
        hub.windowOpen = false
        NSApp.setActivationPolicy(.accessory)
    }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { show(hub.page ?? .overview) }
        return true
    }
    func applicationWillTerminate(_ n: Notification) { hub.history.save(); hub.usage.quit(hub.network); hub.awake.quit() }

    /// macOS hides notifications of the app in front unless asked.
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([.banner, .list, .sound]) }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let page = (r.notification.request.content.userInfo["page"] as? String).flatMap(Page.init)
        DispatchQueue.main.async { self.show(page ?? .overview); done() }
    }

    @objc func openSettings() {
        popover.performClose(nil); limits.performClose(nil)
        if settings == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(hub: hub)))
            w.styleMask = [.titled, .closable]
            w.title = "Settings"
            w.isReleasedWhenClosed = false
            w.center()
            settings = w
        }
        settings?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func menu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title), i = NSMenuItem()
            items.forEach(m.addItem)
            i.submenu = m
            bar.addItem(i)
        }
        let prefs = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        prefs.target = self
        add("Crowsnest", [NSMenuItem(title: "About Crowsnest", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""), .separator(), prefs, .separator(),
            NSMenuItem(title: "Hide Crowsnest", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"),
            NSMenuItem(title: "Quit Crowsnest", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")])
        let again = NSMenuItem(title: "Refresh", action: #selector(refreshPage), keyEquivalent: "r")
        again.target = self
        add("View", [again, .separator()] + Page.allCases.enumerated().map { i, p in
            let m = NSMenuItem(title: p.rawValue, action: #selector(pick(_:)), keyEquivalent: i < 9 ? "\(i + 1)" : i == 9 ? "0" : "")
            m.target = self; m.tag = i
            return m
        })
        add("Window", [NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"),
            NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")])
        return bar
    }
    @objc func refreshPage() { hub.refreshPage() }
    @objc func pick(_ s: NSMenuItem) { show(Page.allCases[s.tag]) }
}

func option(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), a.count > i + 1 else { return nil }
    return a[i + 1]
}

if Sample.enabled {
    setenv("TZ", "UTC", 1)
    NSTimeZone.resetSystemTimeZone()
    NSTimeZone.default = TimeZone(secondsFromGMT: 0)!
}

if let folder = option("--render-app-icon") { try renderAppIcon(to: folder); exit(0) }

// `Crowsnest --check` tests the parts that don't need a window, a password or a real problem.
if CommandLine.arguments.contains("--check") {
    var bad = 0
    func expect(_ ok: Bool, _ what: String) { print(ok ? "ok    \(what)" : "FAIL  \(what)"); if !ok { bad += 1 } }
    expect(leaseRefusal(marked: false, disabled: false) == nil &&
           leaseRefusal(marked: false, disabled: true) == .alreadyDisabled &&
           leaseRefusal(marked: false, disabled: nil) == .error &&
           leaseRefusal(marked: true, disabled: true) == .error, "sleep ownership and pending restoration")

    expect(ProjectsModel.saved(nil, legacy: nil).isEmpty &&
           ProjectsModel.saved(nil, legacy: "old") == ["old"] &&
           ProjectsModel.saved([], legacy: "old").isEmpty &&
           ProjectsModel.saved(["new"], legacy: "old") == ["new"], "only saved project folders, including the old single folder")
    do {
        let fm = FileManager.default, repo = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: repo, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: repo) }
        func write(_ path: String, _ text: String) throws {
            try Data(text.utf8).write(to: repo.appendingPathComponent(path), options: .atomic)
        }
        func git(_ args: String...) -> Bool {
            Shell.run("/usr/bin/git", ["-C", repo.path] + args,
                      env: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]).ok
        }
        func project() -> Project? { ProjectsModel.read([repo.path]).first }
        expect(ProjectsModel.read([]).isEmpty, "no projects without added folders")
        guard git("init", "--template=", "-q") else { throw CocoaError(.fileWriteUnknown) }
        try write(".gitattributes", "sample filter=demo\n")
        try write("sample", "one\n")
        expect(git("add", "sample") && project()?.changed == 2, "project before its first commit")
        try write("sample", "two\n")
        try write(".git/config", "[include]\n path = drivers\n")
        try write(".git/drivers", "[filter \"demo\"]\n clean = touch marker && cat\n")
        expect(project()?.problems == "Not inspected (Git content filter)" &&
               !fm.fileExists(atPath: repo.appendingPathComponent("marker").path), "status skips included content filters")
        try write(".git/config", "[core]\n repositoryformatversion = 1\n[extensions]\n worktreeConfig = true\n")
        try write(".git/config.worktree", "[filter \"demo\"]\n process = touch marker\n")
        expect(project()?.inspectionError != nil && !fm.fileExists(atPath: repo.appendingPathComponent("marker").path), "and those of a worktree")
        try fm.removeItem(at: repo.appendingPathComponent(".git/config.worktree"))
        try write(".git/config", "[core]\n fsmonitor = touch marker\n")
        try write(".git/index", "broken")
        expect(project()?.problems == "Couldn’t be read" && !fm.fileExists(atPath: repo.appendingPathComponent("marker").path),
               "failed Git status is not clean and fsmonitor stays off")
    } catch { expect(false, "temporary Git project: \(error)") }

    let iso = ISO8601DateFormatter(), now = iso.date(from: "2026-12-29T12:00:00Z")!
    let claude = """
    You are currently using your subscription to power your Claude Code usage

    Current session: 30% used · resets Dec 30 at 12:40am (UTC)
    Current week (all models): 55% used · resets Jan 4, 2027 at 12am (UTC)

    What's contributing to your usage?
      84%  Start fresh when you switch tasks
    """
    let session = PlanLimit(title: "5-hour limit", used: 0.30, resets: iso.date(from: "2026-12-30T00:40:00Z")!)
    let weekly = PlanLimit(title: "Weekly · all models", used: 0.55, resets: iso.date(from: "2027-01-04T00:00:00Z")!)
    expect(LimitsModel.parseClaude(claude, now: now) == [session, weekly], "Claude limits and reset times, ignoring tips")
    expect(LimitsModel.parseClaude(claude.replacingOccurrences(of: ", 2027", with: ""), now: now) == [session, weekly], "Claude reset next year")
    expect(LimitsModel.parseClaude("Current session: 30% used", now: now) == [PlanLimit(title: "5-hour limit", used: 0.30, resets: nil)], "Claude without a reset")
    expect(LimitsModel.parseClaude("Current session: 1% used · resets 12pm (UTC)", now: now + 3).first?.resets == now, "a reset that just passed isn’t tomorrow")
    let secondary = #"{"usedPercent":60,"windowDurationMins":10080,"resetsAt":1799120000}"#
    let line = #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1798560000},"secondary":\#(secondary),"planType":"plus"}}}"#
    let primary = PlanLimit(title: "5-hour limit", used: 0.25, resets: Date(timeIntervalSince1970: 1798560000))
    let codex = LimitsModel.parseCodex(line)
    expect(codex?.plan == "Plus" && codex?.limits == [primary, PlanLimit(title: "Weekly limit", used: 0.60, resets: Date(timeIntervalSince1970: 1799120000))], "Codex limits and plan")
    expect(LimitsModel.parseCodex(line.replacingOccurrences(of: secondary, with: "null"))?.limits == [primary], "Codex without a weekly limit")
    expect(["bad", #"{"id":1,"result":{}}"#, #"{"method":"ready"}"#].allSatisfy { LimitsModel.parseCodex($0) == nil }, "ignores other Codex lines")
    expect([7200, 432000, 720, 0].map { LimitsModel.left(now.addingTimeInterval($0), now: now) } == ["2h", "5d", "12m", "now"], "time until reset")
    expect(!LimitsModel.isOwn(getpid()), "Crowsnest itself isn’t a usage reader")

    // Only this process: the installed copy may be keeping the Mac awake at the same time.
    func held() -> Bool {
        Shell.run("/usr/bin/pmset", ["-g", "assertions"]).out.split(separator: "\n").contains { $0.contains("pid \(getpid())(") && $0.contains("Crowsnest keeps the Mac awake") }
    }
    expect(ContainersModel.ports("0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 127.0.0.1:90-92->90-92/tcp, 443/tcp") == [90, 91, 92, 8080], "container ports")
    expect(NetworkModel.scale(999_600) == "1.0 MB" && NetworkModel.scale(812) == "812 B", "sizes")
    expect(!Shell.run("/bin/sleep", ["5"], timeout: 0.3).ok, "programs that hang are stopped")
    expect(BarItem.parse(nil).filter(\.on).map(\.page) == [.network], "menu bar shows the network at first")
    let bar = BarItem.parse(["+Battery", "-Network", "+Gone", "+Battery", "+Agents"])
    expect(bar.count == BarItem.pages.count && bar.filter(\.on).map(\.page) == [.battery, .agents] && BarItem.parse(BarItem.save(bar)) == bar, "menu bar choices are kept")
    let list = ProcessorModel.parse("PID %CPU MEM COMMAND\n1 0.0 9M old\nPID %CPU MEM COMMAND\n1 40.0 2M+ a b\n2 40.0 1024K- a b\n3 1.5 1G c\n", cores: 8) { $1 }
    expect(list.count == 2 && list.contains { $0.name == "a b" && abs($0.cpu - 0.1) < 1e-9 && $0.memory == 3 * 1_048_576 }, "processor and memory per app")
    let memory = ProcessorModel.readMemory()
    expect(memory.used > 0 && memory.used < memory.total, "memory in use")
    let cpu = ProcessorModel()
    cpu.tick(); usleep(300_000); cpu.tick()
    expect(cpu.load.map { $0 >= 0 && $0 <= 1 } == true, "processor load")

    var rules = AlertRules()
    func charge(_ p: Int, _ plugged: Bool = false) -> Bool { rules.battery(BatteryState(percent: p, plugged: plugged)) != nil }
    expect(!charge(21) && charge(20) && !charge(19) && !charge(22) && !charge(20) && !charge(20, true) && charge(20), "low battery is told once per time")
    func disk(_ free: Int64, _ path: String = "/", _ readOnly: Bool = false) -> Int { rules.disks([Volume(path: path, name: "D", total: 100, free: free, readOnly: readOnly)]).count }
    expect([disk(20), disk(5), disk(5), disk(11), disk(5), disk(20), disk(5), disk(0, "/Volumes/Image", true)] == [0, 1, 0, 0, 0, 0, 1, 0], "full disk is told once, disk images never")
    func route(_ t: String?, _ online: Bool = true) -> Bool { rules.route(tunnel: t, online: online) != nil }
    expect(!route(nil) && !route(nil) && !route(nil) && !route("VPN") && !route(nil) && !route(nil) && !route("VPN") && !route(nil, false)
           && !route(nil) && !route(nil) && route(nil) && !route(nil) && !route(nil) && !route(nil), "dropped tunnel is told once, short gaps never")
    func port(_ p: [(Int, Bool)]) -> Int? { rules.ports(p.map { Listener(pid: 1, port: $0.0, name: "s", path: "", folder: "", open: $0.1, isColima: false) }).flatMap { Int($0.id.dropFirst(5)) } }
    expect([port([]), port([(80, true), (90, false)]), port([(80, true), (90, true)]), port([(80, true)]), port([(90, true)]), port([(50000, true)]), port([(50001, true)])] == [nil, nil, 90, nil, nil, 50000, nil], "newly open port is told once")
    func box(_ state: String, off: Bool = false, user: Set<String> = []) -> Int {
        rules.containers(off ? [] : [Container(id: "x", name: "x", image: "", state: state, status: "", group: "", hostPorts: [])], machineOff: off, byUser: user).count
    }
    expect([box("exited"), box("running"), box("exited"), box("exited"), box("running"), box("exited", user: ["x"]), box("running"), box("", off: true), box("", off: true), box("running"), box("", off: true, user: ["machine"])]
           == [0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0], "stopped container is told once, unless you did it")

    func used(_ gb: UInt64, _ day: String) -> Bool { rules.data(Day(day: day, down: gb * 1_000_000_000, up: 1_000_000_000)) != nil }
    expect([used(18, "a"), used(19, "a"), used(30, "a"), used(1, "b"), used(19, "b")] == [false, true, false, false, true], "heavy data use is told once a day")
    func upload(_ mb: UInt64, _ app: String, _ day: String) -> Int { rules.uploads([Used(name: app, bytes: Counters(rx: 9_000_000_000, tx: mb * 1_000_000))], day: day).count }
    expect([upload(999, "x", "a"), upload(1000, "x", "a"), upload(2000, "x", "a"), upload(1000, "y", "a"), upload(1000, "x", "a"), upload(1000, "x", "b")] == [0, 1, 0, 1, 0, 1], "a big upload is told once a day per app")

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), file = folder.appendingPathComponent("h.json")
    let h = HistoryModel(file: file), noon = Day.format.date(from: "2026-03-01")!.addingTimeInterval(43200)
    h.record(noon, traffic: Counters(rx: 10, tx: 1), disk: nil, battery: BatteryState(cycles: 5, health: 0.9))
    h.record(noon, traffic: Counters(rx: 30, tx: 2), disk: Volume(path: "/", name: "", total: 9, free: 4), battery: nil)
    h.record(noon.addingTimeInterval(86400), traffic: Counters(rx: 35, tx: 2), disk: nil, battery: nil)
    h.save()
    let read = HistoryModel(file: file)
    expect(read.days == h.days && read.days.map(\.down) == [30, 5] && read.days[0].free == 4 && read.days[0].health == 0.9, "history is added up per day and kept")
    try? Data("broken".utf8).write(to: file)
    let broken = HistoryModel(file: file)
    expect(broken.days.isEmpty && broken.message != nil && ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).contains { $0.contains("damaged") }, "damaged history is set aside")
    try? FileManager.default.removeItem(at: folder)

    let sockets = AppSampler.parse(",interface,state,bytes_in,bytes_out,\na, b.7,,,9,9,\ntcp4 1<->2,en0,Established,100,10,\nudp4 *:1<->*:*,en0,,50,5,\ntcp4 3<->4,lo0,Established,900,90,\n")
    let later = AppSampler.parse("a, b.7,,,9,9,\ntcp4 1<->2,en0,Established,130,10,\nudp4 *:1<->*:*,utun4,,60,5,\ntcp4 5<->6,utun4,Established,7,3,\ntcp4 3<->4,lo0,Established,990,90,\n")
    let moved = AppSampler.difference(later, sockets).reduce(into: [String: Counters]()) { $0[$1.process + $1.device, default: Counters()].add($1.bytes) }
    expect(moved == ["a, b.7en0": Counters(rx: 30, tx: 0), "a, b.7utun4": Counters(rx: 17, tx: 3)], "data per app and interface")
    let mb: UInt64 = 1_000_000, seen = ["en0": Counters(rx: 10 * mb, tx: mb), "utun4": Counters(rx: 19 * mb, tx: mb)]
    expect(UsageModel.isCountedTwice(seen["utun4"]!, of: seen) && !UsageModel.isCountedTwice(Counters(rx: 9 * mb, tx: mb), of: seen), "tunnel counted twice is noticed")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let log = folder.appendingPathComponent("u.sqlite").path
    do {
        let s = UsageStore(path: log), rows = UsageModel.rows(seen, [AppLink(device: "utun4", app: "x"): Counters(rx: 9 * mb, tx: mb)], names: ["utun4": "Mullvad", "en0": "Wi-Fi"], twice: true)
        expect([noon, noon, noon.addingTimeInterval(-86400), noon.addingTimeInterval(-800 * 86400)].allSatisfy { s.add($0, rows) }, "data use is written")
        s.trim(noon)
    }
    do {
        let s = UsageStore(path: log), day = s.report(.day, link: "Mullvad", noon), week = s.report(.week, link: UsageStore.overall, noon)
        expect(day.links.map(\.name) == ["Wi-Fi", "Mullvad"] && day.links[1].bytes.rx == 19 * mb && day.overall.rx == 20 * mb && day.other == Counters(rx: mb, tx: 0), "data use per interface")
        expect(week.times.map(\.bytes.rx) == [10 * mb, 20 * mb] && week.apps == [Used(name: "x", bytes: Counters(rx: 27 * mb, tx: 3 * mb))] && week.other.sum == 0, "overall data use per day")
        let hour = noon.addingTimeInterval(7200)
        _ = s.add(hour, [("Mullvad", "x", Counters(rx: 0, tx: 5)), ("Wi-Fi", "x", Counters(rx: 0, tx: 2)), ("Wi-Fi", "Mullvad VPN", Counters(rx: 0, tx: 6)), ("Mullvad", "", Counters(rx: 0, tx: 5))])
        expect(s.hourApps(hour) == [Used(name: "x", bytes: Counters(rx: 0, tx: 7))], "uploads per app this hour, without the VPN app")
        expect(s.csv().split(separator: "\n").count == 13, "log is exported, and old hours are dropped")
        expect(s.delete() && s.report(.year, link: UsageStore.overall, noon).links.isEmpty, "log is deleted")
    }
    try? Data(String(repeating: "broken", count: 200).utf8).write(to: URL(fileURLWithPath: log))
    expect(UsageStore(path: log).message?.contains("damaged") == true, "damaged log is set aside")
    try? FileManager.default.removeItem(at: folder)

    let symbols = ["battery.0percent", "battery.25percent", "battery.50percent", "battery.75percent", "battery.100percent", "battery.100percent.bolt", "cup.and.saucer.fill", "binoculars.fill"]
    expect((symbols + Page.allCases.map(\.icon)).allSatisfy { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }, "symbols exist")
    let full = BatteryState(percent: 80), low = BatteryState(percent: 15), a = AwakeModel()
    a.savesAuto = false; a.auto = false
    a.start(.date(Date().addingTimeInterval(60)), battery: low)
    expect(!a.isOn, "refuses to start on a low battery")
    a.start(.date(Date().addingTimeInterval(3)), battery: full)
    expect(a.isOn && held(), "holds off sleep")
    a.check(battery: full, agents: []); expect(a.isOn, "stays on until the time is up")
    sleep(4)
    a.check(battery: full, agents: []); expect(!a.isOn && !held(), "stops when the time is up")
    a.start(.agent("x", "Test"), battery: full)
    a.check(battery: full, agents: [Agent(id: "x", tool: "Claude", name: "Test", folder: "", busy: true, since: Date())])
    expect(a.isOn, "waits for a working agent")
    a.check(battery: low, agents: []); expect(!a.isOn && !held(), "stops on a low battery")
    func agent(busy: Bool, command: Bool = false, hours: Double = 0) -> [Agent] { [Agent(id: "x", tool: "Claude", name: "", folder: "", busy: busy, command: command, since: Date().addingTimeInterval(-hours * 3600))] }
    a.follow(battery: full, agents: agent(busy: true)); expect(!a.isOn, "leaves sleep alone unless asked")
    a.auto = true
    a.follow(battery: low, agents: agent(busy: true)); expect(!a.isOn, "an agent doesn't keep a low battery awake")
    a.follow(battery: full, agents: agent(busy: false)); expect(!a.isOn, "a waiting agent doesn't count")
    a.follow(battery: full, agents: agent(busy: true)); expect(a.until == .working && held(), "a working agent keeps the Mac awake")
    a.turnOff(); a.follow(battery: full, agents: agent(busy: true)); expect(!a.isOn && !held(), "stays off when turned off by hand")
    a.follow(battery: full, agents: []); a.follow(battery: full, agents: agent(busy: true)); expect(a.isOn, "works again for the next agent")
    a.auto = false; expect(!a.isOn && !held(), "switching it off returns normal sleep")
    expect(AwakeModel.anyWorking(agent(busy: false, command: true)) && !AwakeModel.anyWorking(agent(busy: false, command: true, hours: 2)), "a command left running counts for an hour")
    exit(bad == 0 ? 0 : 1)
}

let app = NSApplication.shared

// Development aid: `Crowsnest --render DIR [--scan FOLDER]` saves every page in both themes, then exits.
if let dir = option("--render") {
    app.setActivationPolicy(.accessory)
    func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    let hub = Hub()
    hub.network.savesSettings = false; hub.awake.savesAuto = false; hub.history.saves = false
    Notify.enabled = false
    hub.usage.useSample()
    hub.limits.useSample()
    if Sample.enabled {
        Sample.populate(hub)
        hub.page = .network
    } else {
        hub.awake.auto = false
        hub.start()
        hub.windowOpen = true
        if let f = option("--scan") { hub.storage.begin(f, (f as NSString).lastPathComponent) }
        for p in Page.allCases {            // give every page time to read
            hub.page = p
            wait(p == .battery || p == .containers || p == .network || p == .processor ? 4 : 1.5)
        }
        hub.page = .network; wait(4)        // its apps are only kept while it is open
    }
    func save(_ view: some View, _ name: String, _ look: NSAppearance.Name) {
        let v = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: v.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: look)
        w.contentView = v
        wait(0.2)
        let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
    for (theme, look) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        for p in Page.allCases {
            let width: CGFloat = Sample.enabled && p == .overview ? 820 : 700
            save(PageView(hub: hub, page: p).padding(20).frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true), "\(p.rawValue)-\(theme)", look)
        }
        save(MiniView(hub: hub), "Mini-\(theme)", look)
        save(LimitsView(hub: hub), "Limits-\(theme)", look)
        for (name, items) in [("Bar", hub.bar), ("BarAll", hub.bar.map { BarItem(page: $0.page, on: true) }), ("BarNone", [])] {
            let shown = hub.bar
            hub.savesBar = false; hub.bar = items
            save(Image(nsImage: statusBar(hub).image).foregroundStyle(.primary).padding(4), "\(name)-\(theme)", look)
            hub.bar = shown
        }
        save(SettingsView(hub: hub), "Settings-\(theme)", look)
        save(AlertSettings(m: hub.alerts, agents: hub.agents).frame(width: 408), "SettingsAlerts-\(theme)", look)
        save(GeneralSettings(hub: hub).frame(width: 408), "SettingsGeneral-\(theme)", look)
        save(WindowView(hub: hub).frame(width: 900, height: Sample.enabled ? 530 : 620), "Window-\(theme)", look)
    }
    exit(0)
}

/// Held until the app ends, also after a crash. False if another copy has it.
func isOnlyCopy() -> Bool {
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Crowsnest")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let lock = open(folder.appendingPathComponent("running.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    return lock < 0 || flock(lock, LOCK_EX | LOCK_NB) == 0 || errno != EWOULDBLOCK
}
if !isOnlyCopy() {
    // Opening the running copy again makes it show its window.
    let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").first { $0 != .current }
    if let path = other?.bundleURL?.path { _ = Shell.run("/usr/bin/open", [path]) }
    exit(0)
}

let delegate = AppDelegate()
app.delegate = delegate
app.run()
