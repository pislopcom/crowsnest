import SwiftUI

/// Liquid Glass for Crowsnest's own surfaces. macOS already uses it for the sidebar, the toolbar and the panel.
/// Off until chosen in Settings, and only offered on macOS 26 or later.
enum Glass {
    static let key = "liquidGlass"
    static var available: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return true }
        #endif
        return false
    }
}

/// The desktop, blurred. Glass over a plain background would look flat. Turns solid with Reduce Transparency.
private struct Backdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .underWindowBackground
        v.blendingMode = .behindWindow
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

private struct GlassBackdrop: ViewModifier {
    @AppStorage(Glass.key) var on = false
    func body(content: Content) -> some View {
        let show = on && Glass.available
        return content
            .background { if show { Backdrop().ignoresSafeArea() } }
            .toolbarBackground(show ? .hidden : .automatic, for: .windowToolbar)     // or it is a paler band above the backdrop
    }
}

private struct GlassButtons: ViewModifier {
    @AppStorage(Glass.key) var on = false
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *), on {
            // One container draws all the glass inside it together, which is cheaper. No spacing, so shapes never merge.
            GlassEffectContainer(spacing: 0) { content.buttonStyle(.glass) }
        } else { content }
        #else
        content
        #endif
    }
}

private struct CardSurface: ViewModifier {
    @AppStorage(Glass.key) var on = false
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *), on {
            content.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16))
        } else { content.plainCard() }
        #else
        content.plainCard()
        #endif
    }
}

extension View {
    fileprivate func plainCard() -> some View {
        background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
    @ViewBuilder func glassBackdrop() -> some View { if Sample.enabled { self } else { modifier(GlassBackdrop()) } }
    @ViewBuilder func glassButtons() -> some View { if Sample.enabled { self } else { modifier(GlassButtons()) } }
    @ViewBuilder func cardSurface() -> some View { if Sample.enabled { plainCard() } else { modifier(CardSurface()) } }
}
