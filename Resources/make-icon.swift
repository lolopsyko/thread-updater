// Génère Resources/AppIcon.icns : swift Resources/make-icon.swift
// Dessin : carré arrondi (dégradé bleu-vert), flèches de mise à jour blanches, ampoule jaune.
import AppKit

func render(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = size / 1024

    // Fond : grille d'icône macOS (824 px dans 1024, rayon ~185).
    let tile = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let path = NSBezierPath(roundedRect: tile, xRadius: 185 * s, yRadius: 185 * s)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowBlurRadius = 20 * s
    shadow.shadowOffset = NSSize(width: 0, height: -8 * s)
    shadow.set()
    NSColor.black.setFill()
    path.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: NSColor(red: 0.06, green: 0.70, blue: 0.66, alpha: 1),
               ending: NSColor(red: 0.13, green: 0.27, blue: 0.80, alpha: 1))!.draw(in: path, angle: -60)

    // Symboles SF teintés, centrés.
    func symbol(_ name: String, points: CGFloat, weight: NSFont.Weight, color: NSColor, center: NSPoint) {
        let config = NSImage.SymbolConfiguration(pointSize: points * s, weight: weight)
            .applying(.init(paletteColors: [color]))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return }
        let r = NSRect(x: center.x * s - img.size.width / 2, y: center.y * s - img.size.height / 2,
                       width: img.size.width, height: img.size.height)
        img.draw(in: r)
    }
    symbol("arrow.triangle.2.circlepath", points: 560, weight: .semibold,
           color: .white.withAlphaComponent(0.95), center: NSPoint(x: 512, y: 512))
    symbol("lightbulb.fill", points: 250, weight: .regular,
           color: NSColor(red: 1.0, green: 0.84, blue: 0.25, alpha: 1), center: NSPoint(x: 512, y: 512))

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        let png = render(size: CGFloat(base * scale)).representation(using: .png, properties: [:])!
        try png.write(to: iconset.appendingPathComponent(name))
    }
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", root.appendingPathComponent("AppIcon.icns").path]
try p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "OK : Resources/AppIcon.icns" : "iconutil a échoué")
