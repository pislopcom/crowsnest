import AppKit
import IOKit.pwr_mgt

enum HelperClient {
    static let installedPath = "/Library/PrivilegedHelperTools/\(HelperPaths.label)"
    static var bundledPath: String { Bundle.main.bundlePath + "/Contents/MacOS/crowsnest-helper" }
    static var isReady: Bool { FileManager.default.contentsEqual(atPath: installedPath, andPath: bundledPath) }

    /// Returns the helper reply, or nil if the helper didn't answer. Blocks for up to 3 seconds.
    static func send(_ command: HelperCommand) -> HelperReply? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        setTimeouts(fd, seconds: 3)
        var address = unixAddress(HelperPaths.socket)
        guard withSockaddr(&address, { connect(fd, $0, $1) }) == 0 else { return nil }
        // Only trust a reply that comes from root.
        var uid: uid_t = 1, gid: gid_t = 1
        guard getpeereid(fd, &uid, &gid) == 0, uid == 0 else { return nil }
        guard command.rawValue.withCString({ write(fd, $0, strlen($0)) }) > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 64)
        let n = read(fd, &buffer, buffer.count)
        guard n > 0 else { return nil }
        return HelperReply(rawValue: String(decoding: buffer.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Runs a bundled script through the standard macOS password dialog. Returns an error to show, if any.
    static func admin(_ script: String, _ arguments: [String], _ prompt: String) -> String? {
        // Values are passed as arguments and quoted by AppleScript, never pasted into the script text.
        let source = """
        on run argv
            set c to "/bin/bash"
            repeat with a in (items 2 thru -1 of argv)
                set c to c & " " & quoted form of (a as text)
            end repeat
            do shell script c with prompt (item 1 of argv) with administrator privileges
        end run
        """
        let r = Shell.run("/usr/bin/osascript", ["-e", source, prompt, Bundle.main.bundlePath + "/Contents/Resources/" + script] + arguments, timeout: 300)
        return r.ok || r.err.contains("-128") ? nil : r.err          // -128: cancelled
    }
}

final class AwakeModel: Tool {
    enum Until: Equatable { case date(Date), agent(String, String), working }   // session id and name; any agent
    @Published var until: Until?
    /// Stay awake by itself whenever an agent is working.
    @Published var auto = Sample.defaults?.bool(forKey: "awakeAuto") ?? true {
        didSet {
            if savesAuto { UserDefaults.standard.set(auto, forKey: "awakeAuto") }
            paused = false
            if !auto, until == .working { stop() }
        }
    }
    var savesAuto = true
    @Published private(set) var paused = false // turned off by hand, until the agents are done
    @Published var lid = false                 // also with the lid closed
    @Published var helperReady = !Sample.enabled && HelperClient.isReady
    @Published var outsideLid = false          // sleep was turned off by something other than Crowsnest
    static let lowBattery = 20
    private var assertion = IOPMAssertionID(0)
    private var renewed = -1e9
    private var quietSince: Double?
    private var holding = false                // the helper confirmed that sleep is off
    var isOn: Bool { until != nil }

    override func refresh() {
        helperReady = HelperClient.isReady
        outsideLid = powerFlag("SleepDisabled") == true && !holding
        loaded = true
    }

    func start(_ u: Until, battery: BatteryState?) {
        message = nil
        if let b = battery, !b.plugged, b.percent <= AwakeModel.lowBattery {
            message = "The battery is at \(b.percent)%. Plug in the Mac first."; return
        }
        if assertion == 0 {
            guard IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                              "Crowsnest keeps the Mac awake" as CFString, &assertion) == kIOReturnSuccess else {
                assertion = 0; message = "macOS refused to stay awake."; return
            }
        }
        until = u; quietSince = nil
        setLid(lid)
    }

    func setLid(_ on: Bool) {
        lid = on && helperReady
        guard isOn else { return }
        if lid { renew() } else if holding { release() }
    }

    private func renew() {
        renewed = now()
        DispatchQueue.global(qos: .userInitiated).async {
            let reply = HelperClient.send(.awake), ok = reply == .awake
            DispatchQueue.main.async {
                // It may have been turned off while the helper was answering.
                if ok && !(self.isOn && self.lid) { self.release(); return }
                self.holding = ok
                if !ok {
                    self.lid = false
                    self.message = reply == .alreadyDisabled
                        ? "Sleep is already disabled outside Crowsnest. Turn it back on before using this option."
                        : "The helper couldn’t confirm the sleep setting. Check it before closing the lid."
                }
            }
        }
    }
    private func release(then: (() -> Void)? = nil) {
        holding = false
        DispatchQueue.global(qos: .userInitiated).async {
            let normal = HelperClient.send(.normal) == .normal
            DispatchQueue.main.async {
                if normal { then?() } else { self.message = "The helper couldn’t confirm that sleep was restored. Sleep may still be disabled." }
            }
        }
    }

    func stop(_ reason: String? = nil) {
        guard isOn else { return }
        until = nil
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
        message = reason
        if holding {
            // The lid closed long ago, so macOS won't put the Mac to sleep by itself now.
            let sleep = reason != nil && powerFlag("AppleClamshellState") == true && !NSScreen.screens.contains {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map { CGDisplayIsBuiltin($0) == 0 } ?? false
            }
            release { if sleep { DispatchQueue.global().async { _ = Shell.run("/usr/bin/pmset", ["sleepnow"]) } } }
        }
    }

    /// The user's own click. Without the pause, `auto` would turn it straight on again.
    func turnOff() { stop(); paused = auto }

    /// A command that an agent left running counts for an hour: it may be a build, or a server nobody stops.
    static func anyWorking(_ agents: [Agent]) -> Bool {
        agents.contains { $0.busy || $0.command && $0.since.timeIntervalSinceNow > -3600 }
    }
    func follow(battery: BatteryState?, agents: [Agent]) {
        guard auto else { return }
        guard AwakeModel.anyWorking(agents) else { if paused { paused = false }; return }
        let heat = ProcessInfo.processInfo.thermalState
        if paused || isOn || heat == .serious || heat == .critical { return }
        if let b = battery, !b.plugged, b.percent <= AwakeModel.lowBattery { return }
        start(.working, battery: battery)
    }

    /// Called every second. Does nothing while off.
    func check(battery: BatteryState?, agents: [Agent]) {
        guard let u = until else { return }
        if let b = battery, !b.plugged, b.percent <= AwakeModel.lowBattery { return stop("Turned off because the battery reached \(b.percent)%.") }
        let heat = ProcessInfo.processInfo.thermalState
        if heat == .serious || heat == .critical { return stop("Turned off because the Mac got too hot.") }
        switch u {
        case .date(let d): if d <= Date() { return stop("Turned off because the time was up.") }
        case .agent(let id, let name):
            if agents.contains(where: { $0.id == id && ($0.busy || $0.command) }) { quietSince = nil }
            else if let q = quietSince { if now() - q > 30 { return stop("Turned off because “\(name)” finished.") } }
            else { quietSince = now() }
        case .working:
            if AwakeModel.anyWorking(agents) { quietSince = nil }
            else if let q = quietSince { if now() - q > 30 { return stop("Turned off because no agent is working.") } }
            else { quietSince = now() }
        }
        if lid, now() - renewed > 45 { renew() }
    }

    func installHelper() {
        act {
            let e = HelperClient.admin("install-helper.sh", [HelperClient.bundledPath, String(getuid())],
                "Crowsnest needs your password to install the helper that keeps the Mac awake with the lid closed.")
            return e
        }
    }
    func removeHelper() {
        setLid(false)
        act { HelperClient.admin("uninstall-helper.sh", [], "Crowsnest needs your password to remove its helper.") }
    }
    /// On quit: wait for the answer, so sleep is back to normal before the app is gone.
    func quit() { if holding { _ = HelperClient.send(.normal) } }
}
