import AVFoundation
import AppKit
import Foundation

// Renders a crisp side-by-side / stacked waveform comparison PNG:
// Row 1: Raw original audio (with teal shaded bands for MiaRecorder selected takes)
// Row 2: Human Ground Truth final WAV
// Row 3: MiaRecorder Exported WAV
// Usage: swift scripts/plot_waveform_compare.swift <raw.wav> <human.wav> <mia.wav> <bounds.json> <title> <out.png>

guard CommandLine.arguments.count >= 7 else {
    fputs("Usage: plot_waveform_compare.swift <raw.wav> <human.wav> <mia.wav> <bounds.json> <title> <out.png>\n", stderr)
    exit(1)
}

let rawURL = URL(fileURLWithPath: CommandLine.arguments[1])
let humanURL = URL(fileURLWithPath: CommandLine.arguments[2])
let miaURL = URL(fileURLWithPath: CommandLine.arguments[3])
let boundsURL = URL(fileURLWithPath: CommandLine.arguments[4])
let title = CommandLine.arguments[5]
let outURL = URL(fileURLWithPath: CommandLine.arguments[6])

struct PlotLine: Decodable { let label: String; let start: Double; let end: Double }

func readMono(_ url: URL, maxSeconds: Double? = nil) throws -> (samples: [Float], sr: Double) {
    let f = try AVAudioFile(forReading: url)
    let fmt = f.processingFormat
    let sr = fmt.sampleRate
    let total = maxSeconds.map { min(f.length, AVAudioFramePosition($0 * sr)) } ?? f.length
    let count = AVAudioFrameCount(max(0, total))
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: count)!
    try f.read(into: buf, frameCount: count)
    let ch = buf.floatChannelData![0]
    return (Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength))), sr)
}

func peaks(_ samples: [Float], bins: Int) -> [Float] {
    guard !samples.isEmpty else { return Array(repeating: 0, count: bins) }
    var out = [Float](repeating: 0, count: bins)
    let bs = max(1, samples.count / bins)
    for i in 0..<bins {
        let s = min(samples.count - 1, i * bs)
        let e = i == bins - 1 ? samples.count : min(samples.count, s + bs)
        var m: Float = 0
        for j in s..<e { let a = abs(samples[j]); if a > m { m = a } }
        out[i] = m
    }
    let gMax = max(0.05, out.max() ?? 1.0)
    return out.map { min(1.0, $0 / gMax) }
}

let bounds = (try? JSONDecoder().decode([PlotLine].self, from: Data(contentsOf: boundsURL))) ?? []
let twoRowMode = (rawURL.standardizedFileURL == humanURL.standardizedFileURL) || bounds.isEmpty
let human = try readMono(humanURL)
let mia = try readMono(miaURL)
let rawMax = max(41.0, (bounds.map(\.end).max() ?? 40.0) + 1.0)
let raw: (samples: [Float], sr: Double)? = twoRowMode ? nil : try readMono(rawURL, maxSeconds: rawMax)

let rawDur = raw.map { Double($0.samples.count) / $0.sr } ?? 0
let humanDur = Double(human.samples.count) / human.sr
let miaDur = Double(mia.samples.count) / mia.sr
let sharedXMax = max(rawDur, max(humanDur, miaDur))

let W = 1400
let H = twoRowMode ? 500 : 680
let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: H,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!

NSGraphicsContext.saveGraphicsState()
let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!
NSGraphicsContext.current = ctx
let cg = ctx.cgContext

cg.setFillColor(NSColor(red: 0.985, green: 0.980, blue: 0.968, alpha: 1.0).cgColor)
cg.fill(CGRect(x: 0, y: 0, width: W, height: H))

let padX: CGFloat = 56
let plotW = CGFloat(W) - padX * 2
let bins = 950

func drawString(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat, bold: Bool = false, color: NSColor = .darkGray) {
    let font = bold ? NSFont.systemFont(ofSize: size, weight: .semibold) : NSFont.systemFont(ofSize: size, weight: .regular)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    NSAttributedString(string: text, attributes: attrs).draw(at: NSPoint(x: x, y: y))
}

drawString(title, x: padX, y: CGFloat(H) - 42, size: 22, bold: true, color: NSColor(white: 0.12, alpha: 1))
drawString(String(format: "Same time scale (0 .. %.1fs) — Compare natural dynamics, speech tails & silence valleys directly", sharedXMax),
           x: padX, y: CGFloat(H) - 66, size: 13, color: NSColor(white: 0.42, alpha: 1))

var rows: [(name: String, dur: Double, data: [Float], color: NSColor, isRaw: Bool)] = []
if let raw {
    rows.append(("1. Raw Original (Selected Take Ranges Shaded)", rawDur, raw.samples, NSColor(white: 0.35, alpha: 0.85), true))
    rows.append(("2. Human Final Ground Truth (最终录音)", humanDur, human.samples, NSColor(red: 0.24, green: 0.56, blue: 0.39, alpha: 0.9), false))
    rows.append(("3. MiaRecorder Auto-Export (After Boundary Refiner + Smooth Limiter)", miaDur, mia.samples, NSColor(red: 0.78, green: 0.29, blue: 0.19, alpha: 0.9), false))
} else {
    rows.append(("1. Human Final Ground Truth (最终录音)", humanDur, human.samples, NSColor(red: 0.24, green: 0.56, blue: 0.39, alpha: 0.9), false))
    rows.append(("2. MiaRecorder Auto-Export (After Boundary Refiner + Smooth Limiter)", miaDur, mia.samples, NSColor(red: 0.78, green: 0.29, blue: 0.19, alpha: 0.9), false))
}

let rowH: CGFloat = twoRowMode ? 156 : 148
let rowGap: CGFloat = 34
let topY: CGFloat = CGFloat(H) - 102

for (idx, row) in rows.enumerated() {
    let yBottom = topY - CGFloat(idx + 1) * rowH - CGFloat(idx) * rowGap
    let midY = yBottom + rowH * 0.5

    let card = CGRect(x: padX, y: yBottom, width: plotW, height: rowH)
    cg.setFillColor(NSColor.white.cgColor)
    cg.fill(card)
    cg.setStrokeColor(NSColor(white: 0.86, alpha: 1).cgColor)
    cg.setLineWidth(1)
    cg.stroke(card)

    drawString("\(row.name)  [\(String(format: "%.2fs", row.dur))]", x: padX + 10, y: yBottom + rowH + 6, size: 13, bold: true, color: NSColor(white: 0.18, alpha: 1))

    if row.isRaw {
        for b in bounds {
            let x0 = padX + CGFloat(b.start / sharedXMax) * plotW
            let x1 = padX + CGFloat(b.end / sharedXMax) * plotW
            cg.setFillColor(NSColor(red: 0.24, green: 0.56, blue: 0.39, alpha: 0.14).cgColor)
            cg.fill(CGRect(x: x0, y: yBottom + 1, width: max(1, x1 - x0), height: rowH - 2))
            cg.setStrokeColor(NSColor(red: 0.24, green: 0.56, blue: 0.39, alpha: 0.55).cgColor)
            cg.setLineWidth(1)
            cg.move(to: CGPoint(x: x0, y: yBottom))
            cg.addLine(to: CGPoint(x: x0, y: yBottom + rowH))
            cg.move(to: CGPoint(x: x1, y: yBottom))
            cg.addLine(to: CGPoint(x: x1, y: yBottom + rowH))
            cg.strokePath()
        }
    }

    cg.setStrokeColor(NSColor(white: 0.90, alpha: 1).cgColor)
    cg.move(to: CGPoint(x: padX, y: midY))
    cg.addLine(to: CGPoint(x: padX + plotW, y: midY))
    cg.strokePath()

    // Non-overlapping clean time ticks
    let tickStep: Int
    if sharedXMax > 180 { tickStep = 15 }
    else if sharedXMax > 90 { tickStep = 10 }
    else if sharedXMax > 45 { tickStep = 5 }
    else { tickStep = 2 }

    for t in stride(from: 0, through: Int(ceil(sharedXMax)), by: tickStep) {
        let tx = padX + CGFloat(Double(t) / sharedXMax) * plotW
        cg.setStrokeColor(NSColor(white: 0.92, alpha: 1).cgColor)
        cg.move(to: CGPoint(x: tx, y: yBottom))
        cg.addLine(to: CGPoint(x: tx, y: yBottom + rowH))
        cg.strokePath()
        if idx == rows.count - 1 {
            drawString("\(t)s", x: tx - 8, y: yBottom - 18, size: 11, color: NSColor(white: 0.45, alpha: 1))
        }
    }

    // Waveform bars scaled to sharedXMax
    let dataBins = max(10, Int(Double(bins) * (row.dur / sharedXMax)))
    let pk = peaks(row.data, bins: dataBins)
    let rowDrawW = plotW * CGFloat(row.dur / sharedXMax)
    let step = rowDrawW / CGFloat(dataBins)
    cg.setFillColor(row.color.cgColor)
    for i in 0..<pk.count {
        let amp = CGFloat(max(0.015, pk[i])) * (rowH * 0.44)
        let x = padX + CGFloat(i) * step
        cg.fill(CGRect(x: x, y: midY - amp, width: max(1.0, step * 0.8), height: amp * 2))
    }
}

NSGraphicsContext.restoreGraphicsState()
let png = bitmap.representation(using: .png, properties: [:])!
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try png.write(to: outURL)
print("Saved waveform comparison to \(outURL.path)")
