import SwiftUI

struct ProcessorPage: View {
    @ObservedObject var m: ProcessorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 24) {
                Figure(label: "Processor", value: m.load.map(ProcessorModel.percent) ?? "…", detail: "of \(ProcessorModel.cores) cores")
                Figure(label: "Memory used", value: ProcessorModel.size(m.memory.used), detail: "of \(ProcessorModel.size(m.memory.total))")
                Figure(label: "Memory pressure", value: m.memory.words, detail: m.memory.swapped > 0 ? "\(ProcessorModel.size(m.memory.swapped)) moved to disk" : "Nothing moved to disk")
            }
            LineChart(series: [.init(color: .used, values: m.history)], top: 1, height: 100, topText: "100%",
                      describe: { ProcessorModel.percent(m.history[$0]) }, label: "Processor load over the last 2 minutes")
            list("Using the processor most", \.cpu) { String(format: "%.1f%%", $0 * 100) }
            list("Using the most memory", \.memory, ProcessorModel.size)
            Note("An app’s share is of the whole Mac. Activity Monitor counts per core, so its figures are up to \(ProcessorModel.cores) times higher.")
        }
    }
    func list(_ title: String, _ key: KeyPath<AppLoad, Double>, _ text: @escaping (Double) -> String) -> some View {
        let top = Array(m.apps.sorted { $0[keyPath: key] > $1[keyPath: key] }.prefix(8))
        return VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.headline).padding(.bottom, 4)
            if !m.loaded { Note("Measuring…") }
            ForEach(top) { a in
                Line(on: nil, title: a.name, detail: "") {
                    Bar(share: a[keyPath: key] / max(top[0][keyPath: key], 1e-9), color: .used, height: 4).frame(width: 160)
                    Text(text(a[keyPath: key])).monospacedDigit().foregroundStyle(.secondary).frame(width: 72, alignment: .trailing)
                }
            }
        }
    }
}
