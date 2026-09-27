import AppKit

// F₇* is AG(3, 2) with one vertex deleted. Draw (x, y, z) ∈ {0, 1}³
// except (0, 0, 0), and highlight z = 1: a four-element rank-three flat.
// The cube edges are visual guides, not the full set of matroid lines.
// Keep the artwork procedural so the command-line build needs no design tools.
func point(_ x: Int, _ y: Int, _ z: Int) -> NSPoint {
    NSPoint(x: 512 + 252 * CGFloat(x - y),
            y: 502 - 146 * CGFloat(x + y) + 292 * CGFloat(z))
}

func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func path(_ points: [NSPoint], closed: Bool = false) -> NSBezierPath {
    let result = NSBezierPath()
    result.move(to: points[0])
    for point in points.dropFirst() { result.line(to: point) }
    if closed { result.close() }
    result.lineJoinStyle = .round
    result.lineCapStyle = .round
    return result
}

func withShadow(color: NSColor, blur: CGFloat, offset: CGFloat, draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color
    shadow.shadowBlurRadius = blur
    shadow.shadowOffset = NSSize(width: 0, height: offset)
    shadow.set()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}

func drawIcon(pixels: Int) {
    let small = pixels <= 32
    let tile = NSBezierPath(roundedRect: NSRect(x: 56, y: 56, width: 912, height: 912),
                            xRadius: 208, yRadius: 208)
    withShadow(color: color(0x163552, alpha: 0.16), blur: 16, offset: -8) {
        color(0xEEF4FA).setFill()
        tile.fill()
    }
    NSGradient(starting: color(0xFCFEFF), ending: color(0xDFE9F4))!
        .draw(in: tile, angle: -90)
    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    let rim = NSBezierPath(roundedRect: NSRect(x: 59, y: 59, width: 906, height: 906),
                           xRadius: 205, yRadius: 205)
    rim.lineWidth = 5
    color(0xFFFFFF, alpha: 0.8).setStroke()
    rim.stroke()
    NSGraphicsContext.restoreGraphicsState()

    let top = [point(0, 0, 1), point(1, 0, 1), point(1, 1, 1), point(0, 1, 1)]
    let bottom = [point(0, 1, 0), point(1, 1, 0), point(1, 0, 0)]

    // The remaining three vertices recede, leaving the selected flat prominent.
    let frame = path(bottom)
    for (x, y) in [(0, 1), (1, 1), (1, 0)] {
        frame.move(to: point(x, y, 0))
        frame.line(to: point(x, y, 1))
    }
    frame.lineWidth = small ? 22 : 15
    color(0x7796B5).setStroke()
    frame.stroke()

    let flat = path(top, closed: true)
    withShadow(color: color(0x125BBA, alpha: 0.22), blur: 26, offset: -16) {
        color(0x167CDA).setFill()
        flat.fill()
    }
    NSGradient(colorsAndLocations: (color(0x65DBED), 0),
               (color(0x289FE8), 0.48), (color(0x2464DA), 1))!
        .draw(in: flat, angle: -72)
    flat.lineWidth = small ? 12 : 7
    color(0x1469C4, alpha: 0.65).setStroke()
    flat.stroke()
    let litEdge = path([top[3], top[0], top[1]])
    litEdge.lineWidth = small ? 8 : 5
    color(0xC8F7FF, alpha: 0.9).setStroke()
    litEdge.stroke()

    for center in bottom {
        let radius: CGFloat = small ? 31 : 25
        let dot = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                            width: 2 * radius, height: 2 * radius))
        color(0x456889).setFill()
        dot.fill()
    }
    for center in top {
        let radius: CGFloat = small ? 38 : 32
        let dot = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                            width: 2 * radius, height: 2 * radius))
        withShadow(color: color(0x124D93, alpha: 0.22), blur: 7, offset: -4) {
            color(0xFFFFFF).setFill()
            dot.fill()
        }
        dot.lineWidth = small ? 7 : 4
        color(0x287AC5).setStroke()
        dot.stroke()
    }
}

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: swift scripts/icon.swift <destination.iconset>\n", stderr)
    exit(1)
}
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
for (name, pixels) in [("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
                       ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
                       ("icon_512x512", 512), ("icon_512x512@2x", 1024)] {
    // Explicit pixel storage avoids lockFocus() doubling output on Retina displays.
    // Supersample small sizes so diagonal edges stay clean in Finder and menus.
    let renderSize = max(pixels, 256)
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: renderSize, pixelsHigh: renderSize,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(renderSize) / 1024)
    transform.concat()
    drawIcon(pixels: pixels)
    NSGraphicsContext.restoreGraphicsState()

    let output: NSBitmapImageRep
    if renderSize == pixels {
        output = bitmap
    } else {
        output = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: output)
        NSGraphicsContext.current!.imageInterpolation = .high
        bitmap.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
    }
    try output.representation(using: .png, properties: [:])!
        .write(to: destination.appendingPathComponent(name + ".png"))
}
