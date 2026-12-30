import Charts
import SwiftUI

final class UsageView: ObservableObject {
    @Published var date: Date?          // under the pointer
    @Published var allApps = false
    @Published var allTimes = false
}

struct UsagePage: View {
    @ObservedObject var m: UsageModel
    @ObservedObject var network: NetworkModel
    var hub: Hub
    @StateObject var view = UsageView()

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Picker("", selection: $m.span) { ForEach(UsageSpan.allCases, id: \.self) { Text($0.rawValue) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            if let s = m.message { Note(s) }
            if let r = m.report {
                if r.links.isEmpty { Note("Nothing recorded in this time. The first figures appear within a minute.") } else {
                    links(r)
                    chart(r)
                    apps(r)
                    log(r)
                }
            } else { Note("Reading…") }
            HStack {
                Note("Kept per hour for two years, in a file on this Mac. Only counted while Crowsnest runs.")
                Spacer()
                Button("Export…") { m.export() }.help("Save the whole log as a CSV file")
                Button("Delete…") {
                    hub.question = Question(title: "Delete the data use log?", text: "All figures per interface and app are removed. The daily figures on the History page are kept.", button: "Delete") { m.delete() }
                }
            }
        }
    }

    var title: String { UsagePage.name(m.link) }
    static func name(_ link: String) -> String { link == UsageStore.overall ? "Overall" : link.isEmpty ? "Unknown" : link }

    func links(_ r: UsageReport) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Interfaces and tunnels").font(.headline).padding(.bottom, 4)
            linkRow(Used(name: UsageStore.overall, bytes: r.overall))
            ForEach(r.links) { linkRow($0) }
            Note("Tunnel traffic also crosses Wi-Fi or Ethernet, so Overall counts only those. Choose one to see its apps.").font(.caption).padding(.top, 4)
        }
    }
    func linkRow(_ u: Used) -> some View {
        let on = u.name == m.link
        return Button { m.link = u.name } label: {
            HStack {
                Text(UsagePage.name(u.name)).fontWeight(on ? .semibold : .regular).lineLimit(1)
                Spacer()
                BytesText(bytes: u.bytes)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color.accentColor.opacity(0.18) : .clear))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }

    func when(_ d: Date) -> String {
        m.span.byHour ? d.formatted(.dateTime.weekday(.abbreviated).hour().minute()) : d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    func chart(_ r: UsageReport) -> some View {
        let unit = m.span.unit
        let picked = view.date.flatMap { d in r.times.first { Calendar.current.isDate($0.date, equalTo: d, toGranularity: unit) } }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                if let p = picked { Text(when(p.date)).font(.callout); BytesText(bytes: p.bytes) }
            }
            Chart {
                ForEach(r.times) { t in
                    BarMark(x: .value("Time", t.date, unit: unit), y: .value("Bytes", Double(t.bytes.rx))).foregroundStyle(by: .value("Direction", "Download"))
                    BarMark(x: .value("Time", t.date, unit: unit), y: .value("Bytes", Double(t.bytes.tx))).foregroundStyle(by: .value("Direction", "Upload"))
                }
                if let p = picked {
                    RuleMark(x: .value("Time", p.date, unit: unit)).foregroundStyle(Color.secondary.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1))
                }
            }
            .chartForegroundStyleScale(["Download": Color.down, "Upload": Color.up])
            .chartXScale(domain: m.span.range())
            .chartYAxis { AxisMarks(values: .automatic(desiredCount: 3)) { v in AxisGridLine(); AxisValueLabel { Text(NetworkModel.scale(v.as(Double.self) ?? 0)) } } }
            .chartXSelection(value: $view.date)
            .frame(height: 140)
        }
    }

    func apps(_ r: UsageReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(m.link == UsageStore.overall ? "Apps and processes" : "Apps and processes on \(title)").font(.headline).padding(.bottom, 4)
            if !network.recordApps { Note("Recording which apps use the network is turned off in Settings, under General.") }
            else if r.apps.isEmpty { Note("No app traffic recorded in this time.") }
            ForEach(view.allApps ? r.apps : Array(r.apps.prefix(10))) { a in
                HStack(spacing: 8) {
                    AppIcon(name: a.name)
                    Text(a.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    BytesText(bytes: a.bytes)
                }.padding(.vertical, 4)
            }
            if r.apps.count > 10 { Button(view.allApps ? "Show fewer" : "Show all \(r.apps.count)") { view.allApps.toggle() }.controlSize(.small).padding(.vertical, 4) }
            if r.other.sum > 0, !r.apps.isEmpty {
                HStack(spacing: 8) {
                    Color.clear.frame(width: 16, height: 16)
                    Text("Not matched to an app").foregroundStyle(.secondary)
                    Spacer()
                    BytesText(bytes: r.other)
                }.padding(.vertical, 4).help("Packet headers, and connections that opened and closed between two looks")
            }
            Note("Connections are looked at every 10 seconds, so very short ones can be missed. A VPN app’s figure includes traffic from the other apps.")
                .font(.caption).padding(.top, 4)
        }
    }

    func log(_ r: UsageReport) -> some View {
        let times = Array(r.times.filter { $0.bytes.sum > 0 }.reversed())
        return VStack(alignment: .leading, spacing: 0) {
            Text(m.span.byHour ? "Log per hour" : "Log per day").font(.headline).padding(.bottom, 4)
            ForEach(view.allTimes ? times : Array(times.prefix(12))) { t in
                Line(on: nil, title: when(t.date), detail: t.apps.map(\.name).joined(separator: ", ")) { BytesText(bytes: t.bytes) }
            }
            if times.count > 12 { Button(view.allTimes ? "Show fewer" : "Show all \(times.count)") { view.allTimes.toggle() }.controlSize(.small).padding(.top, 8) }
        }
    }
}

struct BytesText: View {
    var bytes: Counters
    var body: some View {
        HStack(spacing: 4) {
            Text("↓ " + NetworkModel.scale(Double(bytes.rx))).frame(width: 80, alignment: .trailing)
            Text("↑ " + NetworkModel.scale(Double(bytes.tx))).frame(width: 80, alignment: .trailing)
        }.font(.callout).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
    }
}

struct AppIcon: View {
    var name: String
    var body: some View {
        Group {
            if let i = AppIcons.icon(name) { Image(nsImage: i).resizable() }
            else { Image(systemName: "terminal").foregroundStyle(.secondary) }
        }.frame(width: 16, height: 16)
    }
}
