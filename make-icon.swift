// Draws the app icon and writes a 1024px PNG. Usage: swift make-icon.swift <out.png>
import AppKit

let size = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
    bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: size, height: size)

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Rounded-square plate in the standard macOS icon proportions.
let plate = NSRect(x: 100, y: 100, width: 824, height: 824)
let path = NSBezierPath(roundedRect: plate, xRadius: 185, yRadius: 185)
NSGradient(
    starting: NSColor(calibratedRed: 0.20, green: 0.22, blue: 0.26, alpha: 1),
    ending: NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.11, alpha: 1))!
    .draw(in: path, angle: -90)

func symbol(_ name: String, pointSize: CGFloat, colors: [NSColor]) -> NSImage {
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        .applying(NSImage.SymbolConfiguration(paletteColors: colors))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)!
        .withSymbolConfiguration(config)!
}

func draw(_ image: NSImage, centeredAt center: NSPoint) {
    let s = image.size
    image.draw(in: NSRect(x: center.x - s.width / 2, y: center.y - s.height / 2, width: s.width, height: s.height))
}

let green = NSColor(calibratedRed: 0.45, green: 0.90, blue: 0.40, alpha: 1)
draw(symbol("computermouse.fill", pointSize: 400, colors: [.white]), centeredAt: NSPoint(x: 512, y: 580))
draw(symbol("battery.75percent", pointSize: 190, colors: [NSColor.white.withAlphaComponent(0.85), green]),
     centeredAt: NSPoint(x: 512, y: 255))

NSGraphicsContext.restoreGraphicsState()
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
