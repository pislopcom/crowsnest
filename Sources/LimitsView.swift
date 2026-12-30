import SwiftUI

struct LimitsView: View {
    let hub: Hub
    @ObservedObject var m: LimitsModel
    private var claude: Bool { LimitsModel.hasClaude }
    private var codex: Bool { LimitsModel.hasCodex }

    init(hub: Hub) { self.hub = hub; m = hub.limits }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { clock in
            VStack(alignment: .leading, spacing: 8) {
                if claude { section("Claude Code", m.claude, Sample.enabled ? Sample.date : clock.date) }
                if claude && codex { Divider() }
                if codex { section("Codex", m.codex, Sample.enabled ? Sample.date : clock.date) }
                if !claude && !codex {
                    Text("Claude Code and Codex aren’t installed.").font(.callout).foregroundStyle(.secondary)
                }
                VStack(spacing: 0) {
                    Button { m.refreshNow() } label: {
                        HStack {
                            Text("Refresh")
                            Spacer()
                            if m.busy { pill("Updating…") }
                            else if let updated = m.updated { pill("Updated " + ago(updated)) }
                        }.frame(height: 26).contentShape(Rectangle())
                    }.modifier(MenuHighlight())
                    if claude || codex {
                        HStack(spacing: 0) {
                            if claude { usage("Claude", "https://claude.ai/settings/usage") }
                            if codex { usage("Codex", "https://chatgpt.com/codex/settings/usage") }
                        }.accessibilityElement(children: .contain).accessibilityLabel("Usage settings")
                    }
                }
                Divider()
                Button { NSApp.terminate(nil) } label: {
                    Text("Quit Crowsnest").frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: 22).contentShape(Rectangle())
                }.modifier(MenuHighlight())
            }.buttonStyle(.plain)
        }.padding(14).frame(width: 280).fixedSize(horizontal: false, vertical: true)
    }

    private func section(_ name: String, _ usage: PlanUsage, _ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).fontWeight(.medium)
                    if let version = usage.version { Text("Version \(version)").font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                Button { hub.openWindow?(.agents) } label: { pill("Open") }
                    .modifier(MenuHighlight()).help("Open Agents in Crowsnest")
            }
            Divider()
            Text("PLAN USAGE LIMITS" + (usage.plan.map { " · " + $0.uppercased() } ?? ""))
                .font(.caption.bold()).foregroundStyle(.secondary)
            if usage.limits.isEmpty && usage.error == nil {
                Text("Reading…").font(.callout).foregroundStyle(.secondary).frame(height: 78)
            }
            ForEach(usage.limits) { limit in
                row(limit, now).opacity(usage.error == nil ? 1 : 0.55)
            }
            if let error = usage.error { Text(error).font(.callout).foregroundStyle(.secondary) }
        }
    }

    private func row(_ limit: PlanLimit, _ now: Date) -> some View {
        let percent = Int((limit.used * 100).rounded())
        let left = limit.resets.map { LimitsModel.left($0, now: now) }
        let reset = left.map { $0 == "now" ? ", resets now" : ", resets in " + $0 } ?? ""
        let color: Color = limit.used >= 0.95 ? .red : limit.used >= 0.8 ? .orange : .primary.opacity(0.55)
        return VStack(spacing: 7) {
            HStack(spacing: 4) {
                Text(limit.title)
                Spacer(minLength: 0)
                Text("\(percent)%" + (left.map { " · Resets " + $0 } ?? ""))
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit().fixedSize()
            }
            Bar(share: limit.used, color: limit.used > 0 ? color : .clear, height: 8)
        }.padding(.vertical, 3).contentShape(Rectangle()).modifier(MenuHighlight())
            .help(limit.resets.map { "Resets " + $0.formatted(date: .complete, time: .standard) } ?? "")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(limit.title), \(percent) percent used\(reset)")
    }

    private func pill(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 2)
            .background(Color.primary.opacity(0.1), in: Capsule())
    }

    private func usage(_ name: String, _ url: String) -> some View {
        Button { NSWorkspace.shared.open(URL(string: url)!) } label: {
            Text("\(name) usage…").frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 26).contentShape(Rectangle())
        }.modifier(MenuHighlight())
    }
}

private struct MenuHighlight: ViewModifier {
    private var hovering = State(initialValue: false)
    func body(content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hovering.wrappedValue ? 0.07 : 0))
                .padding(.horizontal, -4)
        }.onHover { hovering.wrappedValue = $0 }
    }
}
