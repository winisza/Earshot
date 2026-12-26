// Draws the 1024×1024 app icon: a dark rounded square with a waveform and a red record dot.
// Usage: swift make_icon.swift output.png
import AppKit

let size: CGFloat = 1024
let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Body (macOS icon grid: 824pt square, inset 100pt)
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowBlurRadius = 24
shadow.shadowOffset = NSSize(width: 0, height: -10)
shadow.set()
NSColor.black.setFill()
shape.fill()
NSGraphicsContext.restoreGraphicsState()

NSGradient(colors: [NSColor(calibratedRed: 0.20, green: 0.21, blue: 0.30, alpha: 1),
                    NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.13, alpha: 1)])!
    .draw(in: shape, angle: -90)

// Waveform bars
let heights: [CGFloat] = [0.18, 0.34, 0.58, 0.86, 0.62, 0.95, 0.70, 0.42, 0.26, 0.14]
let barWidth: CGFloat = 40
let gap: CGFloat = 26
let totalWidth = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
let startX = body.midX - totalWidth / 2
let centerY = body.midY - 30
let maxHeight: CGFloat = 470
let waveGradient = NSGradient(colors: [NSColor(calibratedRed: 0.45, green: 0.85, blue: 1.0, alpha: 1),
                                       NSColor(calibratedRed: 0.62, green: 0.55, blue: 1.0, alpha: 1)])!
for (index, fraction) in heights.enumerated() {
    let height = max(barWidth, maxHeight * fraction)
    let rect = NSRect(x: startX + CGFloat(index) * (barWidth + gap), y: centerY - height / 2,
                      width: barWidth, height: height)
    waveGradient.draw(in: NSBezierPath(roundedRect: rect, xRadius: barWidth / 2, yRadius: barWidth / 2), angle: 90)
}

// Record dot
let dot = NSRect(x: body.maxX - 250, y: body.maxY - 250, width: 150, height: 150)
NSColor(calibratedRed: 0.10, green: 0.10, blue: 0.15, alpha: 1).setFill()
NSBezierPath(ovalIn: dot.insetBy(dx: -18, dy: -18)).fill()
NSGradient(colors: [NSColor(calibratedRed: 1.0, green: 0.38, blue: 0.35, alpha: 1),
                    NSColor(calibratedRed: 0.86, green: 0.10, blue: 0.16, alpha: 1)])!
    .draw(in: NSBezierPath(ovalIn: dot), angle: -90)

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
