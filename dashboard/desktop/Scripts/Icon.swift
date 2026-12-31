import AppKit

// Render the dashboard's SVG at each resolution, keeping the tile's padding
// and shadow inside the transparent margins of the macOS icon grid.
func render(_ logo: NSImage, pixels: Int) throws -> Data {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw CocoaError(.coderInvalidValue)
    }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    let scale = CGFloat(pixels) / 1024
    context.cgContext.scaleBy(x: scale, y: scale)

    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
                            xRadius: 184, yRadius: 184)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -18 * scale)
    shadow.shadowBlurRadius = 32 * scale
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.26)
    shadow.set()
    NSColor.white.setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()

    let base = NSColor(srgbRed: 0.86, green: 0.91, blue: 0.98, alpha: 1)
    NSGradient(starting: .white, ending: base)?.draw(in: tile, angle: -90)
    NSColor.white.withAlphaComponent(0.7).setStroke()
    tile.lineWidth = 5
    tile.stroke()

    // The original mark occupies the upper left 22.38 x 23 of a 24 x 24 viewBox.
    logo.draw(in: NSRect(x: 214, y: 176, width: 640, height: 640))
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return png
}

guard CommandLine.arguments.count == 3,
      let logo = NSImage(contentsOfFile: CommandLine.arguments[1]) else {
    fputs("Usage: swift Icon.swift favicon.svg output.iconset\n", stderr)
    exit(1)
}
let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let suffix = scale == 1 ? "" : "@2x"
        let filename = "icon_\(size)x\(size)\(suffix).png"
        try render(logo, pixels: size * scale).write(to: output.appendingPathComponent(filename))
    }
}
