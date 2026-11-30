#!/usr/bin/env swift
// Draws the background of the Lucarne .dmg window, at 1x and 2x:
//
//     swift scripts/make-dmg-background.swift <output directory>
//
// Writes background.png (640 × 400) and background@2x.png. scripts/make-dmg.sh merges them into a
// HiDPI background.tiff. Nothing sits in the bottom 40 points: recent Finder keeps a path bar above
// the content even when the toolbar is hidden, which pushes the bottom of the background out of view.
// The layout matches make-dmg.sh: the app icon centered at (160, 205), the
// Applications link at (480, 205), in points from the top left of the window.
import AppKit

let width: CGFloat = 640
let height: CGFloat = 400
let appCenter = CGPoint(x: 160, y: 205)
let applicationsCenter = CGPoint(x: 480, y: 205)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255, alpha: alpha
    )
}

/// Converts a point given from the top left (Finder coordinates) to AppKit's bottom-left origin.
func flip(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x, y: height - point.y) }

func roundedFont(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    guard let descriptor = base.fontDescriptor.withDesign(.rounded) else { return base }
    return NSFont(descriptor: descriptor, size: size) ?? base
}

func drawCentered(_ text: String, font: NSFont, color: NSColor, top: CGFloat) {
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    let size = (text as NSString).size(withAttributes: attributes)
    let origin = CGPoint(x: (width - size.width) / 2, y: height - top - size.height)
    (text as NSString).draw(at: origin, withAttributes: attributes)
}

func draw() {
    // Warm paper, a little darker at the bottom.
    NSGradient(colors: [color(0xFCF8F1), color(0xF1E7D6)])!
        .draw(in: CGRect(x: 0, y: 0, width: width, height: height), angle: -90)

    // The lit window of the icon, as a soft glow behind each drop spot.
    for center in [appCenter, applicationsCenter] {
        NSGradient(colors: [color(0xFFC25C, 0.30), color(0xFFC25C, 0)])!
            .draw(fromCenter: flip(center), radius: 0, toCenter: flip(center), radius: 95, options: [])
    }

    // A few stars, as in the icon's night sky.
    for (x, y, r) in [(58.0, 52.0, 2.2), (590, 40, 2.6), (612, 118, 1.6), (36, 150, 1.6), (560, 340, 2.0), (82, 352, 1.8)] {
        color(0xE0A84A, 0.55).setFill()
        NSBezierPath(ovalIn: CGRect(x: x - r, y: height - y - r, width: r * 2, height: r * 2)).fill()
    }

    drawCentered("Glissez Lucarne dans Applications", font: roundedFont(26, .bold), color: color(0x1A2A52), top: 38)
    drawCentered("…et ouvrez une fenêtre sur vos bases.", font: roundedFont(15, .medium), color: color(0x5B6B82), top: 78)

    // Dashed arc from the app to the Applications folder.
    let start = flip(CGPoint(x: appCenter.x + 82, y: appCenter.y - 6))
    let end = flip(CGPoint(x: applicationsCenter.x - 90, y: applicationsCenter.y - 6))
    let control = flip(CGPoint(x: (appCenter.x + applicationsCenter.x) / 2, y: appCenter.y - 58))
    let arc = NSBezierPath()
    arc.move(to: start)
    arc.curve(to: end, controlPoint1: control, controlPoint2: control)
    arc.lineWidth = 4
    arc.lineCapStyle = .round
    arc.setLineDash([2, 11], count: 2, phase: 0)
    color(0xF29A38).setStroke()
    arc.stroke()

    // Arrowhead along the tangent at the end of the curve.
    let angle = atan2(end.y - control.y, end.x - control.x)
    let length: CGFloat = 16
    let spread: CGFloat = .pi / 6.5
    let head = NSBezierPath()
    head.move(to: CGPoint(x: end.x - length * cos(angle - spread), y: end.y - length * sin(angle - spread)))
    head.line(to: end)
    head.line(to: CGPoint(x: end.x - length * cos(angle + spread), y: end.y - length * sin(angle + spread)))
    head.lineWidth = 4
    head.lineCapStyle = .round
    head.lineJoinStyle = .round
    head.stroke()
}

func render(scale: CGFloat, to url: URL) throws {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

guard CommandLine.arguments.count > 1 else {
    FileHandle.standardError.write("usage: swift scripts/make-dmg-background.swift <output directory>\n".data(using: .utf8)!)
    exit(1)
}
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
try render(scale: 1, to: directory.appendingPathComponent("background.png"))
try render(scale: 2, to: directory.appendingPathComponent("background@2x.png"))
