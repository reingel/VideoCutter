// Draws the app icon and writes Resources/AppIcon.icns.
// Run: swift scripts/make_icon.swift   (from the project root)
import AppKit

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let outDir = root.appendingPathComponent("Resources")
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// Draws on a 1024×1024 canvas (scaled to `px`).
func render(px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)

    // Background tile (macOS grid: 824pt tile centred in 1024 with a soft shadow).
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    color(0x1B2033).setFill()
    tilePath.fill()
    ctx.restoreGState()
    NSGradient(starting: color(0x2C3557), ending: color(0x12151F))!.draw(in: tilePath, angle: -90)

    tilePath.addClip()

    // Film strip across the middle, slightly tilted.
    ctx.saveGState()
    ctx.translateBy(x: 512, y: 470)
    ctx.rotate(by: -8 * .pi / 180)
    let stripH: CGFloat = 330, stripW: CGFloat = 1100
    let strip = NSRect(x: -stripW / 2, y: -stripH / 2, width: stripW, height: stripH)
    color(0x0A0B10).setFill()
    NSBezierPath(rect: strip).fill()

    // Sprocket holes.
    color(0xE9EAF0, 0.9).setFill()
    var x = -stripW / 2 + 18
    while x < stripW / 2 {
        for y in [stripH / 2 - 46, -stripH / 2 + 18] {
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: 34, height: 28), xRadius: 6, yRadius: 6).fill()
        }
        x += 64
    }

    // Frames: three takes in different colours.
    let frameH: CGFloat = 200, frameW: CGFloat = 250, gap: CGFloat = 26
    let takes: [(UInt32, UInt32)] = [(0x5DA9E9, 0x2E6CB5), (0xF2B84B, 0xD9762B), (0x6FD08C, 0x2F8F5B)]
    let cutX: CGFloat = frameW / 2 + gap / 2   // between take 2 and 3
    for (i, c) in takes.enumerated() {
        let fx = CGFloat(i - 1) * (frameW + gap) - frameW / 2
        let r = NSRect(x: fx, y: -frameH / 2, width: frameW, height: frameH)
        let p = NSBezierPath(roundedRect: r, xRadius: 14, yRadius: 14)
        NSGradient(starting: color(c.0), ending: color(c.1))!.draw(in: p, angle: -90)
        // A simple "landscape" in each frame: sun + hill.
        color(0xFFFFFF, 0.55).setFill()
        NSBezierPath(ovalIn: NSRect(x: r.minX + 150, y: r.minY + 115, width: 50, height: 50)).fill()
        let hill = NSBezierPath()
        hill.move(to: NSPoint(x: r.minX, y: r.minY))
        hill.line(to: NSPoint(x: r.minX, y: r.minY + 60))
        hill.curve(to: NSPoint(x: r.maxX, y: r.minY + 40),
                   controlPoint1: NSPoint(x: r.minX + 80, y: r.minY + 130),
                   controlPoint2: NSPoint(x: r.minX + 160, y: r.minY + 10))
        hill.line(to: NSPoint(x: r.maxX, y: r.minY))
        hill.close()
        ctx.saveGState(); p.addClip()
        color(0x000000, 0.28).setFill(); hill.fill()
        ctx.restoreGState()
    }

    // Cut line between the takes.
    let cut = NSBezierPath()
    cut.move(to: NSPoint(x: cutX, y: -stripH / 2 - 120))
    cut.line(to: NSPoint(x: cutX, y: stripH / 2 + 60))
    cut.lineWidth = 12
    cut.setLineDash([34, 20], count: 2, phase: 0)
    color(0xFF8A2A).setStroke()
    cut.stroke()
    ctx.restoreGState()

    // Scissors above the cut line.
    let config = NSImage.SymbolConfiguration(pointSize: 230, weight: .semibold)
        .applying(.init(paletteColors: [.white]))
    if let sym = NSImage(systemSymbolName: "scissors", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
        let s = sym.size
        ctx.saveGState()
        ctx.translateBy(x: 662, y: 735)
        ctx.rotate(by: -90 * .pi / 180)
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 16, color: NSColor.black.withAlphaComponent(0.5).cgColor)
        sym.draw(in: NSRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height))
        ctx.restoreGState()
    }

    // Subtle top highlight.
    NSGradient(starting: NSColor.white.withAlphaComponent(0.10), ending: .clear)!
        .draw(in: NSRect(x: 100, y: 600, width: 824, height: 324), angle: -90)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try render(px: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(px: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
try render(px: 1024).write(to: outDir.appendingPathComponent("AppIcon.png"))

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", outDir.appendingPathComponent("AppIcon.icns").path]
try p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns" : "iconutil failed")
