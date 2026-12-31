import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output_iconset_dir>\n", stderr)
    exit(1)
}

let iconsetDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

func renderIcon(pixelSize: Int) -> Data? {
    let s = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = rect.width * 0.225
    let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    cg.saveGState()
    cg.addPath(path)
    cg.clip()

    // Deep obsidian base
    cg.setFillColor(CGColor(srgbRed: 0.06, green: 0.07, blue: 0.13, alpha: 1.0))
    cg.fill(rect)

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    // Aurora radial blobs
    func drawBlob(center: CGPoint, radius: CGFloat, color: (CGFloat, CGFloat, CGFloat, CGFloat)) {
        let colors = [
            CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: color.3),
            CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 0.0)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
            cg.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
        }
    }

    drawBlob(center: CGPoint(x: s * 0.28, y: s * 0.72), radius: s * 0.55, color: (0.42, 0.28, 0.94, 0.95))
    drawBlob(center: CGPoint(x: s * 0.74, y: s * 0.34), radius: s * 0.52, color: (0.14, 0.76, 0.84, 0.85))
    drawBlob(center: CGPoint(x: s * 0.52, y: s * 0.50), radius: s * 0.48, color: (0.88, 0.34, 0.72, 0.55))

    // Subtle specular top rim
    cg.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
    cg.setLineWidth(max(1.0, s * 0.014))
    cg.addPath(path)
    cg.strokePath()

    // Minimalist waveform bars centered
    let barHeights: [CGFloat] = [0.16, 0.34, 0.50, 0.30, 0.42, 0.20]
    let barCount = barHeights.count
    let barWidth = s * 0.052
    let spacing = s * 0.042
    let totalWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * spacing
    let startX = (s - totalWidth) / 2.0

    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.04, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
    cg.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.94))

    for (i, hRatio) in barHeights.enumerated() {
        let h = s * hRatio
        let x = startX + CGFloat(i) * (barWidth + spacing)
        let y = (s - h) / 2.0
        let barRect = CGRect(x: x, y: y, width: barWidth, height: h)
        let barPath = CGPath(roundedRect: barRect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil)
        cg.addPath(barPath)
        cg.fillPath()
    }

    cg.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    return rep.representation(using: .png, properties: [:])
}

let entries: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, size) in entries {
    guard let png = renderIcon(pixelSize: size) else {
        fputs("Failed to render \(filename)\n", stderr)
        exit(1)
    }
    try png.write(to: iconsetDir.appendingPathComponent(filename))
}
