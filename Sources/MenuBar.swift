import SwiftUI

/// One tool that can show something in the menu bar.
struct BarItem: Identifiable, Equatable {
    var id: Page { page }
    var page: Page, on: Bool

    static let pages = Page.allCases.filter { $0 != .overview && $0 != .usage && $0 != .history }
    /// All tools in the chosen order, saved as "+Network", "-Storage" and so on. Until something is chosen, only the network speed shows.
    static func parse(_ saved: [String]?) -> [BarItem] {
        var out: [BarItem] = []
        for s in saved ?? ["+" + Page.network.rawValue] {
            guard let p = Page(rawValue: String(s.dropFirst())), pages.contains(p), !out.contains(where: { $0.page == p }) else { continue }
            out.append(BarItem(page: p, on: s.hasPrefix("+")))
        }
        return out + pages.filter { p in !out.contains { $0.page == p } }.map { BarItem(page: $0, on: false) }
    }
    static func save(_ items: [BarItem]) -> [String] { items.map { ($0.on ? "+" : "-") + $0.page.rawValue } }

    var about: String {
        switch page {
        case .overview, .usage, .history: return ""
        case .network: return "Upload and download speed"
        case .processor: return "Processor load"
        case .storage: return "Free space"
        case .battery: return "Charge"
        case .awake: return "A cup while the Mac stays awake, with the minutes left"
        case .agents: return "How many are working"
        case .projects: return "How many have loose ends"
        case .containers: return "How many are running"
        case .ports: return "How many are in use"
        }
    }
}

/// What the menu bar shows now, and the same in words.
func statusBar(_ hub: Hub) -> (image: NSImage, text: String) {
    var parts: [NSImage] = [], words: [String] = []
    func add(_ symbol: String, _ text: String, _ description: String) {
        parts.append(barPart(symbol, text)); words.append(description)
    }
    for i in hub.bar where i.on {
        let icon = i.page.icon
        switch i.page {
        case .overview, .usage, .history: break
        case .network:
            let m = hub.network
            parts.append(networkPart(m, m.rate))
            words.append("Download \(m.format(m.rate.down)), upload \(m.format(m.rate.up))")
        case .processor:
            guard let l = hub.processor.load else { break }
            add(icon, ProcessorModel.percent(l), "Processor \(ProcessorModel.percent(l)), memory pressure \(hub.processor.memory.words.lowercased())")
        case .storage:
            guard let v = hub.storage.startup else { break }
            add(icon, StorageModel.size(Double(v.free), short: true), "\(StorageModel.size(Double(v.free))) free")
        case .battery:
            guard let b = hub.battery.state else { break }
            let level = [0, 25, 50, 75, 100].min { abs($0 - b.percent) < abs($1 - b.percent) }!
            add(b.plugged ? "battery.100percent.bolt" : "battery.\(level)percent", "\(b.percent)%", "Battery \(b.percent)%\(b.charging ? ", charging" : b.plugged ? ", plugged in" : "")")
        case .awake:
            let a = hub.awake
            var left = ""
            if case .date(let d) = a.until { left = "\(max(1, Int(ceil(d.timeIntervalSinceNow / 60))))m" }
            add(a.isOn || a.outsideLid ? "cup.and.saucer.fill" : icon, left, AwakePage.status(a))
        case .agents:
            let a = hub.agents
            add(icon, a.loaded ? "\(a.busy)" : "–", a.loaded ? "Agents: \(a.busy) working, \(a.waiting) waiting for you" : "Agents")
        case .projects:
            let p = hub.projects
            if p.unread > 0 { add(icon, "?", "Projects: \(p.unread) not inspected, \(p.loose) with loose ends") }
            else { add(icon, p.loaded ? "\(p.loose)" : "–", p.loaded ? "Projects: \(p.loose) with loose ends" : "Projects") }
        case .containers:
            let c = hub.containers
            add(icon, c.loaded ? "\(c.active)" : "–", c.loaded ? "Containers: \(c.active) running" : "Containers")
        case .ports:
            let n = Set(hub.ports.list.map(\.port)).count
            add(icon, hub.ports.loaded ? "\(n)" : "–", hub.ports.loaded ? "Ports: \(n) in use" : "Ports")
        }
    }
    // Never empty: there would be nothing left to click.
    if parts.isEmpty { add("binoculars.fill", "", "Crowsnest") }
    let gap: CGFloat = 9
    let width = parts.reduce(0) { $0 + $1.size.width } + gap * CGFloat(parts.count - 1)
    let image = NSImage(size: NSSize(width: width, height: 22), flipped: false) { _ in
        var x: CGFloat = 0
        for p in parts { p.draw(in: NSRect(origin: NSPoint(x: x, y: 0), size: p.size)); x += p.size.width + gap }
        return true
    }
    image.isTemplate = true
    return (image, words.joined(separator: "\n"))
}

/// A symbol with a short text after it.
private func barPart(_ symbol: String, _ text: String) -> NSImage {
    let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 12, weight: .medium)) ?? NSImage()
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.black]
    let t = (text as NSString).size(withAttributes: attrs), w = ceil(icon.size.width)
    return NSImage(size: NSSize(width: text.isEmpty ? w : w + 3 + ceil(t.width), height: 22), flipped: false) { r in
        icon.draw(in: NSRect(x: 0, y: (r.height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height))
        (text as NSString).draw(at: NSPoint(x: w + 3, y: (r.height - t.height) / 2), withAttributes: attrs)
        return true
    }
}

/// Upload above download. The width is fixed per style, so neighbouring items do not shift.
private func networkPart(_ m: NetworkModel, _ r: Rate) -> NSImage {
    let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
    func width(_ s: String) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: font]).width) }
    let text: (Double) -> String, size: NSSize
    switch m.barStyle {
    case .speed: text = m.format; size = NSSize(width: width("↓ 88.8 MB/s"), height: 22)
    case .compact: text = m.short; size = NSSize(width: width("↓ 88.8M"), height: 22)
    case .icon: text = { _ in "" }; size = NSSize(width: 20, height: 22)
    }
    let icon = m.barStyle == .icon
    let image = NSImage(size: size, flipped: false) { rect in
        for (arrow, v, top) in [("↑", r.up, true), ("↓", r.down, false)] {
            // As an icon, an arrow is solid while there is real traffic and faint otherwise.
            let color = NSColor.black.withAlphaComponent(icon && v < 1000 ? 0.35 : 1)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: icon ? NSFont.systemFont(ofSize: 13, weight: .semibold) : font, .foregroundColor: color]
            if icon {
                (arrow as NSString).draw(at: NSPoint(x: top ? 0 : 10, y: 3), withAttributes: attrs)
                continue
            }
            let s = text(v), y: CGFloat = top ? 10.5 : 0.5
            (arrow as NSString).draw(at: NSPoint(x: 0, y: y), withAttributes: attrs)
            (s as NSString).draw(at: NSPoint(x: rect.width - width(s), y: y), withAttributes: attrs)
        }
        return true
    }
    return image
}
