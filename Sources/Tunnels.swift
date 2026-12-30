import Foundation

/// Who is behind each tunnel. macOS only allows names like utun4 and hands out the next free
/// number, so the number says nothing: ask the owners instead.
struct TunnelOwners {
    var names: [String: String] = [:]     // interface -> owner
    var details: [String: String] = [:]   // interface -> where it exits
    var offline: [Link] = []              // known VPNs without a working tunnel
    var mullvadDevice: String?
    var mullvadIP: String?

    static func load() -> TunnelOwners {
        var o = TunnelOwners()
        o.offline = Network.disconnectedVPNs()
        o.readAgents()
        o.readMullvad()
        return o
    }

    /// Apple's services and VPNs from System Settings or the App Store tag their interfaces.
    private mutating func readAgents() {
        var dev = ""
        for line in Network.run("/sbin/ifconfig", ["-v"]).split(separator: "\n") {
            if line.first != "\t", let c = line.firstIndex(of: ":") { dev = String(line[..<c]) }
            guard Network.isTunnel(dev), let r = line.range(of: "agent domain:") else { continue }
            let rest = line[r.upperBound...]
            if rest.hasPrefix("com.apple.rapport") { names[dev] = "Apple Rapport" }
            else if rest.hasPrefix("ids") { names[dev] = "Apple Identity Services" }
            else if rest.hasPrefix("NetworkExtension"), let d = rest.range(of: "desc:\"") {
                let desc = rest[d.upperBound...].prefix { $0 != "\"" }
                if desc.hasPrefix("VPN: ") { names[dev] = String(desc.dropFirst(5)) }
            }
        }
    }

    private struct Status: Decodable {
        struct Endpoint: Decodable { var tunnel_interface: String? }
        struct Location: Decodable { var ipv4, hostname, city, country: String? }
        var endpoint: Endpoint?
        var location: Location?
    }
    private struct State: Decodable { var state: String }
    private struct Full: Decodable { var details: Status }

    private mutating func readMullvad() {
        let paths = ["/usr/local/bin/mullvad", "/Applications/Mullvad VPN.app/Contents/Resources/mullvad"]
        guard let cli = paths.first(where: FileManager.default.isExecutableFile) else { return }
        let data = Data(Network.run(cli, ["status", "--json"]).utf8)
        guard let state = try? JSONDecoder().decode(State.self, from: data).state else { return }
        // `details` has another shape in some states, so it may fail on its own.
        let d = (try? JSONDecoder().decode(Full.self, from: data))?.details
        if let dev = d?.endpoint?.tunnel_interface {
            names[dev] = "Mullvad"
            let l = d?.location
            details[dev] = [[l?.city, l?.country].compactMap { $0 }.joined(separator: ", "), l?.hostname ?? ""]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            if state == "connected" { mullvadDevice = dev; mullvadIP = l?.ipv4 }
        }
        if state != "connected" {
            offline.insert(Link(id: "mullvad", name: "Mullvad", device: nil, isTunnel: true, state: .disconnected,
                                status: state == "error" ? "Error" : state.capitalized), at: 0)
        }
    }
}
