import MiaCore
import SwiftUI

struct LightweightWaveformView: View {
    let take: Take
    let peaks: [Float]
    let playheadProgress: Double?
    let onTrimChanged: (Double, Double) -> Void

    @State private var dragStartTrim: Double?
    @State private var dragEndTrim: Double?

    private var fullDuration: Double {
        max(0.05, take.endTime - take.startTime)
    }

    private var activeTrimStart: Double { dragStartTrim ?? take.trimStart }
    private var activeTrimEnd: Double { dragEndTrim ?? take.trimEnd }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let height = max(1, geo.size.height)
            let startFrac = max(0, min(1, (activeTrimStart - take.startTime) / fullDuration))
            let endFrac = max(startFrac, min(1, (activeTrimEnd - take.startTime) / fullDuration))

            ZStack(alignment: .leading) {
                Canvas { context, size in
                    // Background muted-word highlights
                    for word in take.words where word.isMuted {
                        let ws = max(0, min(1, (word.startTime - take.startTime) / fullDuration))
                        let we = max(ws, min(1, (word.endTime - take.startTime) / fullDuration))
                        let rect = CGRect(x: ws * size.width, y: 0, width: max(2, (we - ws) * size.width), height: size.height)
                        context.fill(Path(rect), with: .color(Color.red.opacity(0.18)))
                    }

                    // Waveform bars
                    guard !peaks.isEmpty else { return }
                    let count = peaks.count
                    let step = size.width / CGFloat(count)
                    let barW = max(1.5, step * 0.58)
                    let midY = size.height / 2

                    for i in 0..<count {
                        let frac = Double(i) / Double(count)
                        let amp = CGFloat(max(0.06, peaks[i]))
                        let barH = amp * (size.height * 0.80)
                        let x = CGFloat(i) * step + (step - barW) / 2
                        let rect = CGRect(x: x, y: midY - barH / 2, width: barW, height: barH)

                        let inTrim = frac >= startFrac && frac <= endFrac
                        let absTime = take.startTime + frac * fullDuration
                        let isMutedWord = take.words.contains { $0.isMuted && absTime >= $0.startTime && absTime <= $0.endTime }

                        let color: Color
                        if isMutedWord {
                            color = Color.red.opacity(0.45)
                        } else if inTrim {
                            color = MiaTheme.accent.opacity(0.85)
                        } else {
                            color = MiaTheme.mutedText.opacity(0.32)
                        }
                        context.fill(Path(roundedRect: rect, cornerRadius: barW / 2), with: .color(color))
                    }

                    // Playhead
                    if let progress = playheadProgress {
                        let px = max(0, min(1, startFrac + progress * (endFrac - startFrac))) * size.width
                        var p = Path()
                        p.move(to: CGPoint(x: px, y: 0))
                        p.addLine(to: CGPoint(x: px, y: size.height))
                        context.stroke(p, with: .color(MiaTheme.primaryText), lineWidth: 1.5)
                    }
                }

                // Shaded excluded left/right regions
                if startFrac > 0.002 {
                    Rectangle()
                        .fill(Color.black.opacity(0.08))
                        .frame(width: width * startFrac, height: height)
                }
                if endFrac < 0.998 {
                    Rectangle()
                        .fill(Color.black.opacity(0.08))
                        .frame(width: width * (1 - endFrac), height: height)
                        .offset(x: width * endFrac)
                }

                // Left trim handle
                trimHandle
                    .offset(x: max(0, width * startFrac - 5))
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                let frac = max(0, min(endFrac - 0.05, Double(value.location.x / width)))
                                dragStartTrim = take.startTime + frac * fullDuration
                            }
                            .onEnded { _ in
                                if let s = dragStartTrim {
                                    onTrimChanged(s, activeTrimEnd)
                                }
                                dragStartTrim = nil
                            }
                    )

                // Right trim handle
                trimHandle
                    .offset(x: min(width - 10, width * endFrac - 5))
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                let frac = max(startFrac + 0.05, min(1, Double(value.location.x / width)))
                                dragEndTrim = take.startTime + frac * fullDuration
                            }
                            .onEnded { _ in
                                if let e = dragEndTrim {
                                    onTrimChanged(activeTrimStart, e)
                                }
                                dragEndTrim = nil
                            }
                    )
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background(MiaTheme.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .frame(height: 54)
    }

    private var trimHandle: some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(MiaTheme.primaryText.opacity(0.78))
            .frame(width: 10, height: 40)
            .overlay(
                RoundedRectangle(cornerRadius: 1)
                    .fill(MiaTheme.surface)
                    .frame(width: 2, height: 14)
            )
            .help("拖动微调起止边界")
    }
}
