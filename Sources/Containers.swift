import Foundation

struct Container: Identifiable {
    var id: String, name: String, image: String, state: String, status: String, group: String
    var hostPorts: [Int]
    var usage: String?
    var running: Bool { state == "running" }
}

final class ContainersModel: Tool {
    struct Machine { var name: String, running: Bool, detail: String }
    @Published var machine: Machine?
    @Published var installed = true
    @Published var list: [Container] = []
    @Published var working: String?        // what is being done, while it is
    static let machineID = "machine"
    private(set) var readFailed = false
    private(set) var stoppedByUser = Set<String>()     // here in Crowsnest, until seen running again
    private var usage: [String: String] = [:]
    private var measuring = false
    var active: Int { list.filter(\.running).count }

    override func refresh() {
        load(ContainersModel.read) { r in
            self.installed = r.installed; self.machine = r.machine
            self.list = r.list.map { var c = $0; c.usage = self.usage[c.id]; return c }
            if let e = r.error { self.message = e }
            self.readFailed = r.failed
            if self.working == nil {
                self.stoppedByUser.subtract(r.list.filter(\.running).map(\.id))
                if r.machine?.running == true { self.stoppedByUser.remove(ContainersModel.machineID) }
            }
        }
    }

    static func read() -> (installed: Bool, machine: Machine?, list: [Container], error: String?, failed: Bool) {
        let hasColima = Shell.find("colima") != nil
        guard hasColima || Shell.find("docker") != nil else { return (false, nil, [], nil, false) }
        var machine: Machine?
        if hasColima {
            struct C: Decodable { var name, status: String; var cpus: Int?; var memory: Int64? }
            let r = Shell.run("colima", ["list", "--json"])
            let all = r.out.split(separator: "\n").compactMap { try? JSONDecoder().decode(C.self, from: Data($0.utf8)) }
            if let c = all.first(where: { $0.name == "default" }) ?? all.first {
                machine = Machine(name: c.name, running: c.status == "Running",
                                  detail: "\(c.cpus ?? 0) CPUs, up to \((c.memory ?? 0) >> 30) GB of memory")
            }
            if machine?.running != true { return (true, machine ?? Machine(name: "default", running: false, detail: ""), [], nil, !r.ok) }
        }
        let format = ["{{.ID}}", "{{.Names}}", "{{.Image}}", "{{.State}}", "{{.Status}}", "{{.Ports}}",
                      "{{.Label \"com.docker.compose.project\"}}", "{{.Label \"k3d.cluster\"}}"].joined(separator: "\t")
        let r = Shell.run("docker", ["ps", "-a", "--format", format])
        let list = r.out.split(separator: "\n").compactMap { line -> Container? in
            let f = line.components(separatedBy: "\t")
            guard f.count == 8 else { return nil }
            return Container(id: f[0], name: f[1], image: f[2], state: f[3], status: f[4], group: f[6].isEmpty ? f[7] : f[6], hostPorts: ports(f[5]))
        }.sorted { ($0.running ? 0 : 1, $0.group, $0.name) < ($1.running ? 0 : 1, $1.group, $1.name) }
        return (true, machine, list, r.ok ? nil : r.err, !r.ok)
    }

    /// "0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 0.0.0.0:90-91->90-91/tcp" -> [90, 91, 8080]
    static func ports(_ s: String) -> [Int] {
        var out = Set<Int>()
        for part in s.components(separatedBy: ", ") {
            guard let arrow = part.range(of: "->") else { continue }
            let host = part[..<arrow.lowerBound].split(separator: ":").last ?? ""
            let ends = host.split(separator: "-").compactMap { Int($0) }
            if let a = ends.first, let b = ends.last, a <= b, b - a < 1000 { out.formUnion(a...b) }
        }
        return out.sorted()
    }

    /// Takes about two seconds, so it runs apart from the list.
    func measure() {
        guard !measuring, active > 0 else { return }
        measuring = true
        DispatchQueue.global(qos: .utility).async {
            let out = Shell.run("docker", ["stats", "--no-stream", "--format", "{{.ID}}\t{{.CPUPerc}}\t{{.MemUsage}}"]).out
            var u: [String: String] = [:]
            for l in out.split(separator: "\n") {
                let f = l.components(separatedBy: "\t")
                if f.count == 3 { u[f[0]] = "\(f[1]) CPU · \(f[2].components(separatedBy: " / ")[0])" }
            }
            DispatchQueue.main.async {
                self.measuring = false; self.usage = u
                self.list = self.list.map { var c = $0; c.usage = u[c.id]; return c }
            }
        }
    }

    func set(_ c: Container, running: Bool) {
        if !running { stoppedByUser.insert(c.id) }
        run(running ? "Starting \(c.name)…" : "Stopping \(c.name)…", "docker", [running ? "start" : "stop", c.id], 60)
    }
    func setMachine(running: Bool) {
        if !running { stoppedByUser.insert(ContainersModel.machineID) }
        run(running ? "Starting Colima…" : "Stopping Colima…", "colima", [running ? "start" : "stop"], 300)
    }
    private func run(_ label: String, _ tool: String, _ args: [String], _ timeout: Double) {
        guard working == nil else { return }
        working = label
        act {
            let r = Shell.run(tool, args, timeout: timeout)
            DispatchQueue.main.async { self.working = nil }
            return r.ok ? nil : String(r.err.suffix(300))
        }
    }
}
