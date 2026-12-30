import SwiftUI

extension Color { static let used = Color.down }

struct StoragePage: View {
    @ObservedObject var m: StorageModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(m.volumes) { VolumeView(v: $0) }
            explorer.padding(.top, 6)
            if let s = m.message { note(s) }
        }
    }

    func note(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(.secondary).monospacedDigit().fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder var explorer: some View {
        if let r = m.running {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Scanning \(r.title)…").font(.callout)
                    note("\(m.seenFiles.formatted()) files, \(StorageModel.size(Double(m.seenBytes)))")
                }
                Spacer()
                Button("Cancel") { m.cancel() }.controlSize(.small)
            }
        } else {
            HStack {
                Text(m.scan == nil ? "What’s using space?" : "Scan again").font(.callout)
                Spacer()
                Button("Home") { m.scanHome() }
                Button("Whole disk") { m.scanDisk() }
                Button("Folder…") { m.chooseFolder() }
            }.controlSize(.small)
        }
        if let s = m.scan { results(s) }
    }

    @ViewBuilder func results(_ s: Scan) -> some View {
        let root = s.folder(0), here = s.folder(m.trail.last!)
        Picker("", selection: $m.tab) { ForEach(StorageTab.allCases, id: \.self) { Text($0.rawValue) } }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        if m.tab == .folders {
            HStack(spacing: 6) {
                if m.trail.count > 1 {
                    Button { m.back() } label: { Image(systemName: "chevron.left").frame(width: 14, height: 16).contentShape(Rectangle()) }
                        .buttonStyle(.plain).help("Back").accessibilityLabel("Back")
                }
                Text(m.trail.count > 1 ? String(cString: here.name) : s.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(StorageModel.size(Double(here.bytes))).monospacedDigit()
            }.font(.callout)
        }
        let rows = m.tab == .folders ? m.rows : m.largest
        let top = Double(rows.first?.bytes ?? 1)
        LazyVStack(spacing: 0) {
            ForEach(rows) { r in StorageRowView(r: r, share: Double(r.bytes) / top, m: m, showsFolder: m.tab == .files) }
        }
        note("\(root.files.formatted()) files in \(String(format: "%.1f", m.seconds)) seconds")
        if root.failed > 0 {
            HStack(alignment: .firstTextBaseline) {
                note("macOS blocked \(root.failed.formatted()) folder\(root.failed == 1 ? "" : "s"). Full Disk Access lets Crowsnest read most of them.")
                Spacer()
                Button("Settings…") { m.openPrivacySettings() }.controlSize(.small)
            }
        }
    }

}

struct Bar: View {
    var share: Double
    var color: Color
    var height: CGFloat
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(color).frame(width: max(g.size.width * min(max(share, 0), 1), height))
            }
        }.frame(height: height)
    }
}

struct VolumeView: View {
    var v: Volume
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(v.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                if v.isLow { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityLabel("Almost full") }
                Text("\(StorageModel.size(Double(v.free))) free").fontWeight(.semibold).monospacedDigit()
            }.font(.callout)
            Bar(share: v.used, color: v.isLow ? .red : .used, height: 6)
        }
        .help("\(StorageModel.size(Double(v.total - v.free))) used of \(StorageModel.size(Double(v.total)))")
        .accessibilityElement(children: .combine)
    }
}

struct StorageRowView: View {
    var r: StorageRow
    var share: Double
    var m: StorageModel
    var showsFolder: Bool
    var body: some View {
        Button { if let d = r.dir { m.open(d) } else { m.reveal(r.path) } } label: {
            HStack(spacing: 8) {
                Image(systemName: r.dir == nil ? "doc" : "folder.fill").foregroundStyle(.secondary).frame(width: 16)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(r.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(StorageModel.size(Double(r.bytes))).foregroundStyle(.secondary).monospacedDigit()
                    }
                    if showsFolder {
                        Text((r.path as NSString).deletingLastPathComponent.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    } else { Bar(share: share, color: .used, height: 3) }
                }
                Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary).opacity(r.dir == nil ? 0 : 1)
            }
            .font(.callout).frame(height: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(r.dir == nil ? "Show in Finder" : r.path)
        .contextMenu { Button("Show in Finder") { m.reveal(r.path) } }
    }
}
