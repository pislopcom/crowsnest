import Foundation

enum Shell {
    /// Apps started from Finder don't get the terminal's PATH.
    static let path = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    static func find(_ tool: String) -> String? {
        path.map { "\($0)/\(tool)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Runs a program without a shell, so nothing in the arguments is interpreted. Stops it after `timeout` seconds.
    static func run(_ tool: String, _ args: [String], timeout: Double = 15, env: [String: String] = [:])
        -> (ok: Bool, out: String, err: String) {
        guard let exe = tool.hasPrefix("/") ? tool : find(tool) else { return (false, "", "\(tool) is not installed") }
        let p = Process(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var e = ProcessInfo.processInfo.environment
        // A terminal's Git directory, index or config must not redirect project reads or --check.
        if exe == "/usr/bin/git" { e = e.filter { !$0.key.hasPrefix("GIT_") } }
        e["PATH"] = path.joined(separator: ":")
        e["LC_ALL"] = "en_US.UTF-8"
        p.environment = e.merging(env) { $1 }
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (false, "", error.localizedDescription) }
        let stop = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
        // Read both at once: a full pipe would block the program.
        var errData = Data()
        let g = DispatchGroup()
        DispatchQueue.global().async(group: g) { errData = err.fileHandleForReading.readDataToEndOfFile() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        g.wait(); p.waitUntilExit(); stop.cancel()
        return (p.terminationStatus == 0, String(decoding: data, as: UTF8.self),
                String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Something that is read in the background and shown on a page.
class Tool: ObservableObject {
    @Published var loaded = false
    @Published var message: String?
    @Published var rexMessage: String?     // why Rex didn't show something
    private(set) var reading = false
    private var again = false
    private var last = -1e9

    func refresh() {}
    func refresh(every seconds: Double) {
        if now() - last >= seconds { last = now(); refresh() }
    }
    /// Skips the call if the previous one is still running.
    func load<T>(_ work: @escaping () -> T, _ show: @escaping (T) -> Void) {
        if Sample.enabled || reading { return }
        reading = true
        DispatchQueue.global(qos: .utility).async {
            let r = work()
            DispatchQueue.main.async {
                self.reading = false; self.loaded = true; show(r)
                if self.again { self.again = false; self.refresh() }
            }
        }
    }
    /// Asked for by the user. A read that is already running may have missed the latest change, so another follows it.
    func refreshNow() {
        last = now()
        if reading { again = true } else { refresh() }
    }
    /// Runs something the user asked for, then reads again.
    func act(_ work: @escaping () -> String?) {
        message = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let error = work()
            DispatchQueue.main.async { self.message = error; self.refresh() }
        }
    }
    func rex(_ work: @escaping () -> String?) {
        rexMessage = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let error = work()
            DispatchQueue.main.async { self.rexMessage = error }
        }
    }
}

func processPath(_ pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
}
/// "/Applications/Foo.app/Contents/…/Foo Helper" -> "Foo"
func appName(_ path: String) -> String? {
    guard let r = path.range(of: ".app/") else { return nil }
    return (String(path[..<r.lowerBound]) as NSString).lastPathComponent
}
/// The app a process belongs to, or its own name.
func programName(_ pid: pid_t, _ raw: String) -> String {
    let path = processPath(pid), file = (path as NSString).lastPathComponent
    return path.contains("Virtualization.VirtualMachine") ? "Virtual machine"
        : raw.hasPrefix("com.apple.WebKit") ? "Web content (Safari and other apps)" : appName(path) ?? (file.hasPrefix(raw) ? file : raw)      // top cuts names at 16 letters
}
func tilde(_ p: String) -> String { Sample.enabled ? p : (p as NSString).abbreviatingWithTildeInPath }
