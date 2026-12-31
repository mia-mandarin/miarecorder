import AppKit
import Foundation

// Generates a clean minimalist macOS app icon (1024x1024 PNG):
// warm terracotta gradient rounded squircle with minimalist white microphone & soundwave bars.

let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "build/icon_1024.png"
let size: CGFloat = 1024

let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size),
    pixelsHigh: Int(size),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!

NSGraphicsContext.saveGraphicsState()
let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!
NSGraphicsContext.current = ctx
let cg = ctx.cgContext

cg.clear(CGRect(x: 0, y: 0, width: size, height: size))

// macOS icon safe inset & squircle
let pad: CGFloat = 92
let rect = CGRect(x: pad, y: pad, width: size - pad * 2, height: size - pad * 2)
let radius: CGFloat = 185
let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

// Subtle drop shadow
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: NSColor.black.withAlphaComponent(0.24).cgColor)
cg.addPath(bgPath)
cg.setFillColor(NSColor(red: 0.784, green: 0.294, blue: 0.192, alpha: 1.0).cgColor)
cg.fillPath()
cg.restoreGState()

// Warm terracotta gradient inside squircle
cg.saveGState()
cg.addPath(bgPath)
cg.clip()

let colorSpace = CGColorSpaceCreateDeviceRGB()
let colors = [
    NSColor(red: 0.855, green: 0.365, blue: 0.243, alpha: 1.0).cgColor,
    NSColor(red: 0.671, green: 0.212, blue: 0.145, alpha: 1.0).cgColor
] as CFArray
let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0])!
cg.drawLinearGradient(gradient, start: CGPoint(x: size * 0.2, y: size * 0.92), end: CGPoint(x: size * 0.8, y: size * 0.08), options: [])

// Subtle soft radial highlight
let glowColors = [
    NSColor.white.withAlphaComponent(0.18).cgColor,
    NSColor.white.withAlphaComponent(0.0).cgColor
] as CFArray
let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0])!
cg.drawRadialGradient(glow, startCenter: CGPoint(x: size * 0.5, y: size * 0.76), startRadius: 0, endCenter: CGPoint(x: size * 0.5, y: size * 0.76), endRadius: 420, options: [])

// Crisp minimalist soundwave bars flanking a sleek capsule microphone
let white = NSColor(red: 1.0, green: 0.985, blue: 0.965, alpha: 0.96).cgColor
cg.setFillColor(white)

let centerX = size * 0.5
let centerY = size * 0.51

// Center mic capsule
let micW: CGFloat = 112
let micH: CGFloat = 228
let micRect = CGRect(x: centerX - micW / 2, y: centerY - micH / 2 + 34, width: micW, height: micH)
cg.addPath(CGPath(roundedRect: micRect, cornerWidth: micW / 2, cornerHeight: micW / 2, transform: nil))
cg.fillPath()

// Mic cradle arc
cg.setStrokeColor(white)
cg.setLineWidth(30)
cg.setLineCap(.round)
let arcRadius: CGFloat = 104
let arcCenter = CGPoint(x: centerX, y: centerY - 6)
cg.addArc(center: arcCenter, radius: arcRadius, startAngle: .pi * 1.06, endAngle: .pi * 1.94, clockwise: false)
cg.strokePath()

// Mic stand stem
cg.move(to: CGPoint(x: centerX, y: arcCenter.y - arcRadius))
cg.addLine(to: CGPoint(x: centerX, y: arcCenter.y - arcRadius - 72))
cg.strokePath()

// Stand base
cg.move(to: CGPoint(x: centerX - 66, y: arcCenter.y - arcRadius - 72))
cg.addLine(to: CGPoint(x: centerX + 66, y: arcCenter.y - arcRadius - 72))
cg.strokePath()

// Flanking subtle soundwave pills
let waveOffsets: [(dx: CGFloat, h: CGFloat, alpha: CGFloat)] = [
    (-196, 150, 0.72),
    (-268, 86, 0.45),
    (196, 150, 0.72),
    (268, 86, 0.45)
]
for w in waveOffsets {
    let bw: CGFloat = 34
    let r = CGRect(x: centerX + w.dx - bw / 2, y: centerY + 10 - w.h / 2, width: bw, height: w.h)
    cg.setFillColor(NSColor(red: 1.0, green: 0.985, blue: 0.965, alpha: w.alpha).cgColor)
    cg.addPath(CGPath(roundedRect: r, cornerWidth: bw / 2, cornerHeight: bw / 2, transform: nil))
    cg.fillPath()
}

cg.restoreGState()
NSGraphicsContext.restoreGraphicsState()

let pngData = bitmap.representation(using: .png, properties: [:])!
let outURL = URL(fileURLWithPath: outputPath)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try pngData.write(to: outURL)
print("Generated icon at \(outputPath)")
