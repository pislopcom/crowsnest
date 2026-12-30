import SwiftUI

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { a in
            let h = a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255,
                           blue: CGFloat(h & 255) / 255, alpha: 1)
        })
    }
    static let down = Color(light: 0x257de0, dark: 0x338ced)
    static let up = Color(light: 0xf47230, dark: 0xe76624)
    static let good = Color(nsColor: .systemGreen)
}

final class Hover: ObservableObject { @Published var index: Int? }

struct NetworkPage: View {
    @ObservedObject var m: NetworkModel
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 24) {
                headline("Download", "arrow.down", .down, m.rate.down, m.total.rx)
                headline("Upload", "arrow.up", .up, m.rate.up, m.total.tx)
            }
            ChartView(m: m, height: 120)
            section("Tunnels") {
                if m.tunnels.isEmpty { note("No tunnels") }
                ForEach(m.tunnels) { TunnelRow(link: $0, m: m) }
            }
            section("IP addresses") {
                ForEach(m.addressed) { AddressRow(link: $0) }
                publicRow
            }
            section("Apps") {
                if let apps = m.apps {
                    if apps.isEmpty { note("No app traffic right now") }
                    ForEach(apps.prefix(10)) { appRow($0) }
                    if !apps.isEmpty, m.links.contains(where: { $0.isTunnel && $0.state == .defaultRoute }) {
                        note("A VPN app’s figure can include traffic from the other apps.")
                    }
                } else { note("Measuring…") }
            }
        }
    }

    func headline(_ title: String, _ icon: String, _ color: Color, _ v: Double, _ total: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: icon).foregroundStyle(color).font(.caption.bold())
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
            Text(m.format(v)).font(.title2.weight(.semibold)).monospacedDigit()
            Text("\(NetworkModel.scale(Double(total))) since launch").font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(width: 148, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }

    func note(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    var publicRow: some View {
        HStack {
            Text("Public").font(.callout)
            Spacer()
            if let ip = m.mullvadIP { CopyText(text: ip).help("Reported by Mullvad") } else {
            if m.publicIPBusy { ProgressView().controlSize(.mini) }
            else if let ip = m.publicIP { CopyText(text: ip) }
            Button(m.publicIP == nil ? "Look up" : "Refresh") { m.lookUpPublicIP() }
                .controlSize(.small).disabled(m.publicIPBusy)
                .help("Asks api.ipify.org, which sees your public address")
            }
        }
    }

    func appRow(_ a: AppUsage) -> some View {
        HStack(spacing: 6) {
            AppIcon(name: a.name)
            Text(a.name).font(.callout).lineLimit(1).truncationMode(.middle)
            Spacer()
            RateText(rate: a.rate, m: m)
        }
    }

}

struct RateText: View {
    var rate: Rate
    var m: NetworkModel
    var body: some View {
        HStack(spacing: 4) {
            Text("↓ " + m.format(rate.down)).frame(width: 70, alignment: .trailing)
            Text("↑ " + m.format(rate.up)).frame(width: 70, alignment: .trailing)
        }
        .font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
    }
}

struct TunnelRow: View {
    var link: Link
    var m: NetworkModel
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 6) {
            Image(systemName: on ? "circle.fill" : "circle").font(.system(size: 7))
                .foregroundStyle(on ? Color.good : Color.secondary)
            Text(link.name).font(.callout).lineLimit(1)
            if let d = link.device, d != link.name { Text(d).font(.caption).foregroundStyle(.secondary) }
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if on { RateText(rate: link.rate, m: m) }
        }
        if let d = link.detail, !d.isEmpty {
            Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(1).padding(.leading, 14)
        }
        }
        .help(help)
        .accessibilityElement(children: .combine)
    }
    var on: Bool { link.state == .defaultRoute || link.state == .active }
    var label: String {
        if let s = link.status { return s }
        switch link.state {
        case .defaultRoute: return "In use"
        case .active: return "Active"
        case .idle: return "Idle"
        case .disconnected: return "Disconnected"
        }
    }
    var help: String {
        switch link.state {
        case .defaultRoute: return "Internet traffic goes through this tunnel"
        case .active: return "Up with an address, but not the route to the internet"
        case .idle: return "No routable address. macOS keeps some of these for its own services"
        case .disconnected: return "This VPN is set up but not connected"
        }
    }
}

struct AddressRow: View {
    var link: Link
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(link.name).font(.callout).lineLimit(1)
            if let d = link.device, d != link.name { Text(d).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                ForEach(link.v4 + link.v6, id: \.self) { CopyText(text: $0) }
            }
        }
    }
}

struct CopyText: View {
    var text: String
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Text(text).font(.system(.caption, design: .monospaced)).lineLimit(1).truncationMode(.middle)
        }
        .buttonStyle(.plain).help("Click to copy \(text)")
    }
}

struct ChartView: View {
    @ObservedObject var m: NetworkModel
    var height: CGFloat = 64
    var caption = true
    var body: some View {
        let top = max(m.history.map { max($0.down, $0.up) }.max() ?? 0, 10_000) * 1.08
        LineChart(series: [.init(color: .up, values: m.history.map(\.up)), .init(color: .down, values: m.history.map(\.down))], top: top, height: height, caption: caption,
                  topText: m.format(top), describe: { "↓ \(m.format(m.history[$0].down))   ↑ \(m.format(m.history[$0].up))" },
                  label: "Download and upload speed over the last 2 minutes")
    }
}

/// The last 2 minutes, one value per second. Seconds before the app started are left empty.
struct LineChart: View {
    struct Series { var color: Color, values: [Double] }
    var series: [Series]
    var top: Double
    var height: CGFloat
    var caption = true
    var topText: String
    var describe: (Int) -> String        // the values at one place in the series
    var label: String
    @StateObject var hover = Hover()

    var body: some View {
        VStack(spacing: 3) {
            GeometryReader { g in
                ZStack(alignment: .topLeading) {
                    Path { p in
                        for y in [0.5, g.size.height - 0.5] {
                            p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y))
                        }
                    }.stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                    ForEach(series.indices, id: \.self) { i in
                        line(g.size, series[i].values).stroke(series[i].color, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                    }
                    if caption, let i = hover.index {
                        Rectangle().fill(Color.secondary.opacity(0.6)).frame(width: 1)
                            .offset(x: g.size.width * CGFloat(i) / CGFloat(NetworkModel.window - 1))
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let p) = phase {
                        let i = Int((p.x / g.size.width * CGFloat(NetworkModel.window - 1)).rounded())
                        hover.index = min(max(i, 0), NetworkModel.window - 1)
                    } else { hover.index = nil }
                }
            }
            .frame(height: height).clipped()
            if caption { HStack {
                if let i = hover.index, i >= first {
                    Text("\(NetworkModel.window - 1 - i) s ago")
                    Spacer()
                    Text(describe(i - first))
                } else {
                    Text("Last 2 minutes")
                    Spacer()
                    Text("Top of chart \(topText)")
                }
            }
            .font(.caption).monospacedDigit().foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    var first: Int { NetworkModel.window - (series.first?.values.count ?? 0) }

    func line(_ s: CGSize, _ values: [Double]) -> Path {
        Path { p in
            p.addLines(values.enumerated().map { i, v in
                CGPoint(x: s.width * CGFloat(first + i) / CGFloat(NetworkModel.window - 1), y: 1 + (s.height - 2) * (1 - v / top))
            })
        }
    }
}
