import AppKit

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
for (name, pixels) in [("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
                       ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
                       ("icon_512x512", 512), ("icon_512x512@2x", 1024)] {
    let image = NSImage(size: NSSize(width: pixels, height: pixels))
    image.lockFocus()
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(pixels) / 1024)
    transform.concat()
    let background = NSBezierPath(roundedRect: NSRect(x: 56, y: 56, width: 912, height: 912), xRadius: 202, yRadius: 202)
    NSGradient(starting: NSColor(srgbRed: 0.26, green: 0.45, blue: 0.64, alpha: 1),
               ending: NSColor(srgbRed: 0.12, green: 0.25, blue: 0.39, alpha: 1))!.draw(in: background, angle: -90)
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.shadowBlurRadius = 22
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    NSColor(srgbRed: 0.98, green: 0.97, blue: 0.93, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 225, y: 175, width: 574, height: 685), xRadius: 34, yRadius: 34).fill()
    NSGraphicsContext.restoreGraphicsState()
    let font = NSFont(name: "Baskerville-Italic", size: 465) ?? NSFont.systemFont(ofSize: 420, weight: .medium)
    ("C" as NSString).draw(at: NSPoint(x: 327, y: 257), withAttributes: [.font: font,
        .foregroundColor: NSColor(srgbRed: 0.18, green: 0.33, blue: 0.46, alpha: 1)])
    NSColor(srgbRed: 0.75, green: 0.61, blue: 0.35, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 338, y: 268, width: 345, height: 13), xRadius: 6, yRadius: 6).fill()
    image.unlockFocus()
    let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
    try bitmap.representation(using: .png, properties: [:])!.write(to: destination.appendingPathComponent(name + ".png"))
}
