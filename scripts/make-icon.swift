#!/usr/bin/env swift
// Draws the Lucarne app icon (a lit dormer window under its little roof) and writes the AppIcon set:
//
//     swift scripts/make-icon.swift [output .appiconset directory]
//
// Defaults to App/Assets.xcassets/AppIcon.appiconset. Everything is drawn on a 1024 grid, macOS icon layout:
// an 824-point rounded square centered on the canvas, shadow included.
import AppKit

let output = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1])
    : URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("App/Assets.xcassets/AppIcon.appiconset")

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255, alpha: alpha
    )
}

func gradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: locations)!
}

/// The window: a rectangle whose top is a half circle.
func archPath(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let radius = width / 2
    path.move(to: CGPoint(x: x, y: y))
    path.addLine(to: CGPoint(x: x, y: y + height - radius))
    path.addArc(center: CGPoint(x: x + radius, y: y + height - radius), radius: radius, startAngle: .pi, endAngle: 0, clockwise: true)
    path.addLine(to: CGPoint(x: x + width, y: y))
    path.closeSubpath()
    return path
}

func draw(_ context: CGContext) {
    // Coordinates: origin bottom left, 1024 × 1024.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Drop shadow under the tile.
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.35))
    context.addPath(squircle)
    context.setFillColor(color(0x10303A))
    context.fillPath()
    context.restoreGState()

    // Night sky, deep blue to teal.
    context.saveGState()
    context.addPath(squircle)
    context.clip()
    context.drawLinearGradient(
        gradient([color(0x1A2A52), color(0x16465C), color(0x0F6B5C)], [0, 0.55, 1]),
        start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: []
    )
    // A few stars.
    for (x, y, r) in [(250.0, 800.0, 6.0), (330, 860, 4), (770, 820, 5), (700, 880, 3.5), (820, 720, 4), (210, 690, 3.5)] {
        context.setFillColor(color(0xFFFFFF, 0.75))
        context.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
    }
    context.restoreGState()

    // Warm glow behind the window.
    context.saveGState()
    context.addPath(squircle)
    context.clip()
    context.drawRadialGradient(
        gradient([color(0xFFD27A, 0.42), color(0xFFD27A, 0.12), color(0xFFD27A, 0)], [0, 0.5, 1]),
        startCenter: CGPoint(x: 512, y: 560), startRadius: 0,
        endCenter: CGPoint(x: 512, y: 560), endRadius: 330, options: []
    )
    context.restoreGState()

    // Dormer, raised so that the roof slope drawn last hides its base.
    context.saveGState()
    context.translateBy(x: 0, y: 60)
    let cheek = CGRect(x: 312, y: 150, width: 400, height: 480)
    context.setFillColor(color(0xE9DFCF))
    context.fill(cheek)
    let roof = CGMutablePath()
    roof.move(to: CGPoint(x: 262, y: 612))
    roof.addLine(to: CGPoint(x: 512, y: 812))
    roof.addLine(to: CGPoint(x: 762, y: 612))
    roof.addLine(to: CGPoint(x: 712, y: 590))
    roof.addLine(to: CGPoint(x: 512, y: 750))
    roof.addLine(to: CGPoint(x: 312, y: 590))
    roof.closeSubpath()
    context.addPath(roof)
    context.setFillColor(color(0xC8553D))
    context.fillPath()
    // Gable under the roof.
    let gable = CGMutablePath()
    gable.move(to: CGPoint(x: 312, y: 590))
    gable.addLine(to: CGPoint(x: 512, y: 750))
    gable.addLine(to: CGPoint(x: 712, y: 590))
    gable.closeSubpath()
    context.addPath(gable)
    context.setFillColor(color(0xE9DFCF))
    context.fillPath()

    // The window, lit from inside.
    let frame = archPath(x: 382, y: 290, width: 260, height: 380)
    context.addPath(frame)
    context.setFillColor(color(0x5B3A29))
    context.fillPath()
    let glass = archPath(x: 404, y: 312, width: 216, height: 336)
    context.saveGState()
    context.addPath(glass)
    context.clip()
    context.drawLinearGradient(
        gradient([color(0xFFE7A3), color(0xFFC25C), color(0xF29A38)], [0, 0.5, 1]),
        start: CGPoint(x: 512, y: 648), end: CGPoint(x: 512, y: 312), options: []
    )
    // Document rows seen through the glass.
    context.setFillColor(color(0xB8642A, 0.35))
    for (index, y) in [372.0, 412, 452, 492].enumerated() {
        let width: CGFloat = [150, 120, 160, 100][index]
        context.fill(CGRect(x: 432, y: y, width: width, height: 12))
    }
    context.restoreGState()
    // Mullions: one upright, one crossbar.
    context.setFillColor(color(0x5B3A29))
    context.fill(CGRect(x: 503, y: 312, width: 18, height: 336))
    context.fill(CGRect(x: 404, y: 520, width: 216, height: 18))
    // Sill.
    context.setFillColor(color(0xD4C6B0))
    context.fill(CGRect(x: 362, y: 268, width: 300, height: 26))
    context.restoreGState()

    // The roof slope the dormer comes out of: slate, with rows of tiles.
    context.saveGState()
    context.addPath(squircle)
    context.clip()
    let slope = CGMutablePath()
    slope.move(to: CGPoint(x: 80, y: 312))
    slope.addLine(to: CGPoint(x: 944, y: 262))
    slope.addLine(to: CGPoint(x: 944, y: 80))
    slope.addLine(to: CGPoint(x: 80, y: 80))
    slope.closeSubpath()
    context.addPath(slope)
    context.clip()
    context.drawLinearGradient(
        gradient([color(0x3A4A63), color(0x1E2A3D)], [0, 1]),
        start: CGPoint(x: 512, y: 312), end: CGPoint(x: 512, y: 100), options: []
    )
    context.setStrokeColor(color(0x101A28, 0.55))
    context.setLineWidth(6)
    for row in 1 ... 5 {
        let drop = CGFloat(row) * 42
        context.move(to: CGPoint(x: 80, y: 312 - drop))
        context.addLine(to: CGPoint(x: 944, y: 262 - drop))
    }
    context.strokePath()
    // Ridge highlight along the top edge.
    context.setStrokeColor(color(0x6F84A3, 0.9))
    context.setLineWidth(8)
    context.move(to: CGPoint(x: 80, y: 312))
    context.addLine(to: CGPoint(x: 944, y: 262))
    context.strokePath()
    context.restoreGState()
}

func render(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let graphics = NSGraphicsContext(bitmapImageRep: rep)!
    let context = graphics.cgContext
    context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    context.interpolationQuality = .high
    context.setShouldAntialias(true)
    draw(context)
    graphics.flushGraphics()
    return rep.representation(using: .png, properties: [:])!
}

try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
var images: [[String: String]] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try render(pixels: points * scale).write(to: output.appendingPathComponent(name))
        images.append(["idiom": "mac", "scale": "\(scale)x", "size": "\(points)x\(points)", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
let json = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try json.write(to: output.appendingPathComponent("Contents.json"))
print("AppIcon written to \(output.path)")
