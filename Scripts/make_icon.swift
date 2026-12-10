// Draws the app icon and writes AppIcon.iconset into the folder given as the first argument.
// Usage: swift Scripts/make_icon.swift <output-folder> && iconutil -c icns <output-folder>/AppIcon.iconset
import AppKit

func drawIcon(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(pixels) / 1024

    // Background tile
    let tile = NSBezierPath(roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s),
                            xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(starting: NSColor(calibratedRed: 0.96, green: 0.33, blue: 0.27, alpha: 1),
               ending: NSColor(calibratedRed: 0.74, green: 0.11, blue: 0.14, alpha: 1))!.draw(in: tile, angle: -90)

    // Page with a folded corner
    let page = NSBezierPath()
    page.move(to: NSPoint(x: 300 * s, y: 215 * s))
    page.line(to: NSPoint(x: 724 * s, y: 215 * s))
    page.line(to: NSPoint(x: 724 * s, y: 660 * s))
    page.line(to: NSPoint(x: 590 * s, y: 810 * s))
    page.line(to: NSPoint(x: 300 * s, y: 810 * s))
    page.close()
    NSColor.white.setFill()
    page.fill()

    let fold = NSBezierPath()
    fold.move(to: NSPoint(x: 590 * s, y: 810 * s))
    fold.line(to: NSPoint(x: 590 * s, y: 660 * s))
    fold.line(to: NSPoint(x: 724 * s, y: 660 * s))
    fold.close()
    NSColor(calibratedWhite: 0.82, alpha: 1).setFill()
    fold.fill()

    // Highlighted "text" lines
    NSColor(calibratedRed: 1, green: 0.85, blue: 0.2, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 350 * s, y: 560 * s, width: 200 * s, height: 44 * s), xRadius: 8 * s, yRadius: 8 * s).fill()
    NSColor(calibratedWhite: 0.78, alpha: 1).setFill()
    for y in [490, 430] as [CGFloat] {
        NSBezierPath(roundedRect: NSRect(x: 350 * s, y: y * s, width: 324 * s, height: 22 * s), xRadius: 11 * s, yRadius: 11 * s).fill()
    }

    // "PDF" label
    let text = NSAttributedString(string: "PDF", attributes: [
        .font: NSFont.systemFont(ofSize: 150 * s, weight: .heavy),
        .foregroundColor: NSColor(calibratedRed: 0.8, green: 0.14, blue: 0.16, alpha: 1),
    ])
    let size = text.size()
    text.draw(at: NSPoint(x: (1024 * s - size.width) / 2, y: 238 * s))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? ".").appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try drawIcon(pixels: base).write(to: output.appendingPathComponent("icon_\(base)x\(base).png"))
    try drawIcon(pixels: base * 2).write(to: output.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
