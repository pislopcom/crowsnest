import AppKit

/// Writes the Finder icon as an .iconset folder, which `iconutil` turns into an .icns file.
func renderAppIcon(to folder: String) throws {
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    for points in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let side = points * scale
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            drawAppIcon(CGFloat(side))
            NSGraphicsContext.restoreGraphicsState()
            try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: folder)
                .appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
        }
    }
}

private func drawAppIcon(_ side: CGFloat) {
    // Apple's icon grid: an 824-point tile on a 1024-point canvas
    let inset = side * 100 / 1024
    let tile = NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: inset, dy: inset)
    let shape = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
    NSGradient(starting: NSColor(srgbRed: 0.42, green: 0.36, blue: 0.86, alpha: 1),
               ending: NSColor(srgbRed: 0.16, green: 0.13, blue: 0.44, alpha: 1))!.draw(in: shape, angle: -90)
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: tile.minX + tile.width * x, y: tile.minY + tile.height * y) }
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: NSRect(origin: p(x, y), size: NSSize(width: tile.width * w, height: tile.height * h)),
                     xRadius: tile.width * r, yRadius: tile.width * r)
    }
    // A ship's crow's nest: mast, pennant and lookout basket
    NSColor.white.setFill()
    box(0.465, 0.14, 0.07, 0.72, 0.03).fill()
    let flag = NSBezierPath()
    flag.move(to: p(0.535, 0.85)); flag.line(to: p(0.77, 0.765)); flag.line(to: p(0.535, 0.68)); flag.close()
    flag.fill()
    let basket = NSBezierPath()
    basket.move(to: p(0.25, 0.50)); basket.line(to: p(0.75, 0.50)); basket.line(to: p(0.67, 0.26)); basket.line(to: p(0.33, 0.26)); basket.close()
    basket.fill()
    box(0.20, 0.47, 0.60, 0.075, 0.035).fill()
}
