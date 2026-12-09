// Draws a 128x128 orientation test card for the dock screen.
// Red top-left, green top-right, blue bottom-left, yellow bottom-right, white arrow pointing up.
// Usage: swift make-test-image.swift <out.png>
import AppKit

let s = 128
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: s, pixelsHigh: s, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let h = CGFloat(s) / 2
// AppKit origin is bottom-left.
NSColor.systemRed.setFill(); NSRect(x: 0, y: h, width: h, height: h).fill()
NSColor.systemGreen.setFill(); NSRect(x: h, y: h, width: h, height: h).fill()
NSColor.systemBlue.setFill(); NSRect(x: 0, y: 0, width: h, height: h).fill()
NSColor.systemYellow.setFill(); NSRect(x: h, y: 0, width: h, height: h).fill()

let arrow = NSBezierPath()
arrow.move(to: NSPoint(x: 64, y: 116))
arrow.line(to: NSPoint(x: 96, y: 76))
arrow.line(to: NSPoint(x: 74, y: 76))
arrow.line(to: NSPoint(x: 74, y: 14))
arrow.line(to: NSPoint(x: 54, y: 14))
arrow.line(to: NSPoint(x: 54, y: 76))
arrow.line(to: NSPoint(x: 32, y: 76))
arrow.close()
NSColor.white.setFill(); arrow.fill()
NSColor.black.setStroke(); arrow.lineWidth = 2; arrow.stroke()

NSGraphicsContext.restoreGraphicsState()
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "test-card.png"
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
