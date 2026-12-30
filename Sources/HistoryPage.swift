import Charts
import SwiftUI

enum Span: Int, CaseIterable {
    case month = 30, quarter = 90, year = 365
    var title: String { self == .year ? "1 year" : "\(rawValue) days" }
}
final class HistoryView: ObservableObject {
    @Published var span = Span.month
    @Published var date: Date?         // under the pointer, in every chart at once
}

struct HistoryPage: View {
    @ObservedObject var m: HistoryModel
    var hub: Hub
    @StateObject var view = HistoryView()

    var body: some View {
        let today = Calendar.current.startOfDay(for: Sample.date)
        let start = Calendar.current.date(byAdding: .day, value: 1 - view.span.rawValue, to: today)!
        let end = Calendar.current.date(byAdding: .day, value: 1, to: today)!
        let days = m.days.filter { $0.date >= start && $0.date < end }
        let picked = view.date.flatMap { d in days.first { Calendar.current.isDate($0.date, inSameDayAs: d) } }
        VStack(alignment: .leading, spacing: 22) {
            Picker("", selection: $view.span) { ForEach(Span.allCases, id: \.self) { Text($0.title).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            if let s = m.message { Note(s) }
            if days.isEmpty { Note("Nothing recorded yet. The first figures appear within a minute.") } else {
                let free = days.filter { $0.free != nil }, health = days.filter { $0.health != nil }
                part("Free space", free.last.map { StorageModel.size(Double($0.free!)) + " free" }, HistoryPage.change(free), picked.flatMap { d in d.free.map { StorageModel.size(Double($0)) } }, picked) {
                    line(free, { Double($0.free!) / 1e9 }, start...end, picked) { "\(Int($0.rounded())) GB" }
                }
                let down = days.reduce(0) { $0 + Double($1.down) }, up = days.reduce(0) { $0 + Double($1.up) }
                part("Data use", "↓ \(NetworkModel.scale(down))  ↑ \(NetworkModel.scale(up))", "Only counted while Crowsnest is running", picked.map { "↓ \(NetworkModel.scale(Double($0.down)))  ↑ \(NetworkModel.scale(Double($0.up)))" }, picked) {
                    traffic(days, start...end, picked)
                }
                if let h = health.last {
                    part("Battery health", ProcessorModel.percent(h.health!), "\(h.cycles ?? 0) charge cycles", picked.flatMap { d in d.health.map { "\(ProcessorModel.percent($0)), \(d.cycles ?? 0) cycles" } }, picked) {
                        line(health, { $0.health! * 100 }, start...end, picked) { "\(Int($0.rounded()))%" }
                    }
                }
            }
            HStack {
                Note("One set of figures a day, kept for two years in a file on this Mac.")
                Spacer()
                Button("Show file") { m.save(); NSWorkspace.shared.activateFileViewerSelecting([m.file]) }.disabled(m.days.isEmpty)
                Button("Delete…") {
                    hub.question = Question(title: "Delete the history?", text: "All recorded days are removed. Recording then starts again from today.", button: "Delete") { m.delete() }
                }.disabled(m.days.isEmpty)
            }
        }
    }

    /// Title and latest figure, or the day under the pointer.
    func part<C: View>(_ title: String, _ value: String?, _ detail: String?, _ pickedValue: String?, _ picked: Day?, @ViewBuilder _ chart: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            HStack(alignment: .firstTextBaseline) {
                Text(value ?? "").font(.title3.weight(.semibold)).monospacedDigit()
                Text(detail ?? "").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let p = picked, let v = pickedValue {
                    Text("\(p.date.formatted(date: .abbreviated, time: .omitted)): \(v)").font(.callout).monospacedDigit()
                }
            }
            chart().chartXSelection(value: $view.date)
        }
    }

    func line(_ days: [Day], _ y: @escaping (Day) -> Double, _ x: ClosedRange<Date>, _ picked: Day?, _ label: @escaping (Double) -> String) -> some View {
        let values = days.map(y), low = values.min() ?? 0, high = values.max() ?? 1
        let room = max((high - low) * 0.15, 1)      // a flat line should look flat
        return Chart {
            ForEach(days) { d in
                LineMark(x: .value("Day", d.date, unit: .day), y: .value("Value", y(d))).foregroundStyle(Color.used).lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
            }
            if let p = picked, days.contains(p) { rule(p) }
            // The last day, or the one under the pointer. Also shows a history that is one day long.
            if let p = picked.flatMap({ p in days.first { $0 == p } }) ?? days.last {
                PointMark(x: .value("Day", p.date, unit: .day), y: .value("Value", y(p))).foregroundStyle(Color.used).symbolSize(60)
            }
        }
        .chartXScale(domain: x).chartYScale(domain: (low - room)...(high + room))
        .chartYAxis { AxisMarks(values: .automatic(desiredCount: 3)) { v in AxisGridLine(); AxisValueLabel { Text(label(v.as(Double.self) ?? 0)) } } }
        .frame(height: 110)
    }

    func traffic(_ days: [Day], _ x: ClosedRange<Date>, _ picked: Day?) -> some View {
        Chart {
            ForEach(days) { d in
                BarMark(x: .value("Day", d.date, unit: .day), y: .value("Bytes", Double(d.down))).foregroundStyle(by: .value("Direction", "Download"))
                BarMark(x: .value("Day", d.date, unit: .day), y: .value("Bytes", Double(d.up))).foregroundStyle(by: .value("Direction", "Upload"))
            }
            if let p = picked { rule(p) }
        }
        .chartForegroundStyleScale(["Download": Color.down, "Upload": Color.up])
        .chartXScale(domain: x)
        .chartYAxis { AxisMarks(values: .automatic(desiredCount: 3)) { v in AxisGridLine(); AxisValueLabel { Text(NetworkModel.scale(v.as(Double.self) ?? 0)) } } }
        .frame(height: 130)
    }

    func rule(_ d: Day) -> some ChartContent {
        RuleMark(x: .value("Day", d.date, unit: .day)).foregroundStyle(Color.secondary.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1))
    }

    static func change(_ days: [Day]) -> String? {
        guard let a = days.first, let b = days.last, a != b else { return nil }
        let diff = Double(b.free! - a.free!)
        return "\(StorageModel.size(abs(diff))) \(diff < 0 ? "less" : "more") than on \(a.date.formatted(date: .abbreviated, time: .omitted))"
    }
}
