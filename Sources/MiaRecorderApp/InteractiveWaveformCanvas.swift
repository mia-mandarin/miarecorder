import AppKit
import MiaCore
import SwiftUI

struct InteractiveWaveformCanvas: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var player: AudioPlayer
    let paragraph: WaveformParagraph
    @Binding var zoomLevel: CGFloat
    let peaks: [Float]
    let envelope: AcousticEnvelope?

    private enum DragMode {
        case resizeLeft(clip: EditableClipRef, origStart: Double, origEnd: Double)
        case resizeRight(clip: EditableClipRef, origStart: Double, origEnd: Double)
        case boxSelect(anchorTime: Double)
    }

    @State private var dragMode: DragMode?
    @State private var dragCurrentTime: Double?
    @State private var dragDeltaLabel: String?
    @State private var hoverCursorIsResize = false
    @State private var pinchBaseZoom: CGFloat?
    @State private var rightClickTime: Double?

    private let waveformHeight: CGFloat = 94
    private let rulerHeight: CGFloat = 20

    private var pStart: Double { paragraph.startTime }
    private var pEnd: Double { paragraph.endTime }
    private var pDur: Double { max(0.1, pEnd - pStart) }

    var body: some View {
        GeometryReader { outer in
            let baseWidth = max(240, outer.size.width)
            let canvasWidth = baseWidth * max(1.0, zoomLevel)

            Group {
                if zoomLevel > 1.01 {
                    ScrollView(.horizontal, showsIndicators: true) {
                        waveformBody(width: canvasWidth)
                            .frame(width: canvasWidth, height: rulerHeight + waveformHeight)
                    }
                } else {
                    waveformBody(width: baseWidth)
                        .frame(width: baseWidth, height: rulerHeight + waveformHeight)
                }
            }
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { scale in
                        if pinchBaseZoom == nil { pinchBaseZoom = zoomLevel }
                        let base = pinchBaseZoom ?? 1.0
                        zoomLevel = max(1.0, min(4.0, base * scale))
                    }
                    .onEnded { _ in
                        pinchBaseZoom = nil
                    }
            )
        }
        .frame(height: rulerHeight + waveformHeight + (zoomLevel > 1.01 ? 10 : 0))
    }

    @ViewBuilder
    private func waveformBody(width: CGFloat) -> some View {
        let contentH = waveformHeight
        ZStack(alignment: .topLeading) {
            // Ruler + Waveform Canvas
            Canvas { context, size in
                let rulerH = rulerHeight
                let waveTop = rulerH
                let waveH = size.height - rulerH
                let midY = waveTop + waveH * 0.5

                // Subtle ruler background
                context.fill(
                    Path(CGRect(x: 0, y: 0, width: size.width, height: rulerH)),
                    with: .color(MiaTheme.elevated.opacity(0.65))
                )

                // Time ticks
                let tickStep = niceTickStep(duration: pDur, width: width)
                let firstTick = ceil(pStart / tickStep) * tickStep
                var t = firstTick
                while t <= pEnd {
                    let x = xForTime(t, width: size.width)
                    var tick = Path()
                    tick.move(to: CGPoint(x: x, y: rulerH - 5))
                    tick.addLine(to: CGPoint(x: x, y: rulerH))
                    context.stroke(tick, with: .color(MiaTheme.mutedText.opacity(0.45)), lineWidth: 1)

                    let label = formatRulerTime(t)
                    context.draw(
                        Text(label)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(MiaTheme.mutedText),
                        at: CGPoint(x: min(size.width - 20, max(18, x)), y: rulerH * 0.42)
                    )
                    t += tickStep
                }

                // Subtle baseline
                var baseLine = Path()
                baseLine.move(to: CGPoint(x: 0, y: midY))
                baseLine.addLine(to: CGPoint(x: size.width, y: midY))
                context.stroke(baseLine, with: .color(MiaTheme.mutedText.opacity(0.18)), lineWidth: 1)

                // Highlighted clip backgrounds (using live preview bounds during drag)
                for clip in paragraph.clips {
                    let bounds = previewBounds(for: clip)
                    let x0 = xForTime(bounds.start, width: size.width)
                    let x1 = xForTime(bounds.end, width: size.width)
                    let rect = CGRect(x: x0, y: waveTop + 4, width: max(3, x1 - x0), height: waveH - 8)
                    let isSelected = (appState.selectedClipSpanId == clip.spanId)
                    let isPlayingThis = player.isPlaying && player.activeClipSpanId == clip.spanId
                    let fillCol: Color
                    let borderCol: Color
                    if isPlayingThis {
                        fillCol = MiaTheme.accent.opacity(0.24)
                        borderCol = MiaTheme.accent
                    } else if clip.hasWarning {
                        fillCol = MiaTheme.amber.opacity(isSelected ? 0.22 : 0.14)
                        borderCol = MiaTheme.amber.opacity(isSelected ? 0.95 : 0.72)
                    } else if clip.isManualAdLib {
                        fillCol = MiaTheme.sage.opacity(isSelected ? 0.24 : 0.15)
                        borderCol = MiaTheme.sage.opacity(isSelected ? 0.95 : 0.70)
                    } else {
                        fillCol = MiaTheme.accent.opacity(isSelected ? 0.22 : 0.13)
                        borderCol = MiaTheme.accent.opacity(isSelected ? 0.95 : 0.62)
                    }
                    let shape = Path(roundedRect: rect, cornerRadius: 6)
                    context.fill(shape, with: .color(fillCol))
                    context.stroke(shape, with: .color(borderCol), lineWidth: isSelected || isPlayingThis ? 2.0 : 1.0)
                }

                // Dimmed + Highlighted Waveform Bars
                if !peaks.isEmpty {
                    let count = peaks.count
                    let step = size.width / CGFloat(count)
                    let barW = max(1.2, min(3.2, step * 0.62))
                    for i in 0..<count {
                        let frac = (Double(i) + 0.5) / Double(count)
                        let absT = pStart + frac * pDur
                        let amp = CGFloat(max(0.03, peaks[i]))
                        let barH = amp * (waveH * 0.78)
                        let x = CGFloat(i) * step + (step - barW) / 2
                        let rect = CGRect(x: x, y: midY - barH / 2, width: barW, height: barH)

                        let hitClip = paragraph.clips.first { c in
                            let b = previewBounds(for: c)
                            return absT >= b.start && absT <= b.end
                        }
                        let barColor: Color
                        if let c = hitClip {
                            if c.hasWarning {
                                barColor = MiaTheme.amber.opacity(0.92)
                            } else if c.isManualAdLib {
                                barColor = MiaTheme.sage.opacity(0.92)
                            } else {
                                barColor = MiaTheme.accent.opacity(0.92)
                            }
                        } else {
                            barColor = MiaTheme.mutedText.opacity(0.32)
                        }
                        context.fill(Path(roundedRect: rect, cornerRadius: barW / 2), with: .color(barColor))
                    }
                }

                // Left / Right drag handles drawn cleanly on every highlighted clip
                for clip in paragraph.clips {
                    let bounds = previewBounds(for: clip)
                    let x0 = xForTime(bounds.start, width: size.width)
                    let x1 = xForTime(bounds.end, width: size.width)
                    let isSelected = (appState.selectedClipSpanId == clip.spanId)
                    let handleColor = clip.hasWarning ? MiaTheme.amber : (clip.isManualAdLib ? MiaTheme.sage : MiaTheme.accent)
                    let hH: CGFloat = isSelected ? 28 : 20
                    let hW: CGFloat = isSelected ? 4.0 : 3.0
                    context.fill(
                        Path(roundedRect: CGRect(x: x0 - hW * 0.5, y: midY - hH * 0.5, width: hW, height: hH), cornerRadius: hW * 0.5),
                        with: .color(handleColor)
                    )
                    context.fill(
                        Path(roundedRect: CGRect(x: x1 - hW * 0.5, y: midY - hH * 0.5, width: hW, height: hH), cornerRadius: hW * 0.5),
                        with: .color(handleColor)
                    )
                }

                // Amber warning markers at exact timestamp
                for w in paragraph.warnings {
                    guard let wt = w.timestamp, wt >= pStart, wt <= pEnd else { continue }
                    let wx = xForTime(wt, width: size.width)
                    let dot = CGRect(x: wx - 4, y: waveTop + 1, width: 8, height: 8)
                    context.fill(Path(ellipseIn: dot), with: .color(MiaTheme.amber))
                    context.stroke(Path(ellipseIn: dot), with: .color(Color.white), lineWidth: 1)
                }

                // Live box-select preview while dragging on dimmed area
                if case .boxSelect(let anchor) = dragMode, let cur = dragCurrentTime {
                    let lo = min(anchor, cur)
                    let hi = max(anchor, cur)
                    let x0 = xForTime(lo, width: size.width)
                    let x1 = xForTime(hi, width: size.width)
                    let rect = CGRect(x: x0, y: waveTop + 4, width: max(2, x1 - x0), height: waveH - 8)
                    let shape = Path(roundedRect: rect, cornerRadius: 6)
                    context.fill(shape, with: .color(MiaTheme.sage.opacity(0.22)))
                    context.stroke(
                        shape,
                        with: .color(MiaTheme.sage),
                        style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])
                    )
                }

                // Live Playhead
                if let playT = activePlayheadTime(in: paragraph) {
                    let px = xForTime(playT, width: size.width)
                    let phColor: Color = (player.isPlaying && player.playbackMode == .raw)
                        ? Color.blue.opacity(0.85)
                        : MiaTheme.primaryText
                    var line = Path()
                    line.move(to: CGPoint(x: px, y: 0))
                    line.addLine(to: CGPoint(x: px, y: size.height))
                    context.stroke(line, with: .color(phColor), lineWidth: 1.8)

                    var head = Path()
                    head.move(to: CGPoint(x: px - 5, y: 0))
                    head.addLine(to: CGPoint(x: px + 5, y: 0))
                    head.addLine(to: CGPoint(x: px, y: 7))
                    head.closeSubpath()
                    context.fill(head, with: .color(phColor))
                }
            }
            .frame(width: width, height: rulerHeight + contentH)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    rightClickTime = timeForX(loc.x, width: width)
                    let nearEdge = hitTestEdge(atX: loc.x, width: width) != nil
                    if nearEdge != hoverCursorIsResize {
                        hoverCursorIsResize = nearEdge
                        if nearEdge {
                            NSCursor.resizeLeftRight.set()
                        } else {
                            NSCursor.crosshair.set()
                        }
                    }
                case .ended:
                    if hoverCursorIsResize {
                        hoverCursorIsResize = false
                    }
                    NSCursor.arrow.set()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let startX = value.startLocation.x
                        let curX = value.location.x
                        let dist = abs(curX - startX)

                        if dragMode == nil && dist >= 4 {
                            if let hit = hitTestEdge(atX: startX, width: width) {
                                if hit.isLeft {
                                    dragMode = .resizeLeft(clip: hit.clip, origStart: hit.clip.startTime, origEnd: hit.clip.endTime)
                                } else {
                                    dragMode = .resizeRight(clip: hit.clip, origStart: hit.clip.startTime, origEnd: hit.clip.endTime)
                                }
                                appState.selectedClipSpanId = hit.clip.spanId
                                appState.selectedParagraphId = paragraph.id
                            } else if hitTestClip(atX: startX, width: width) == nil {
                                let anchor = timeForX(startX, width: width)
                                dragMode = .boxSelect(anchorTime: anchor)
                                appState.selectedParagraphId = paragraph.id
                            }
                        }

                        guard let mode = dragMode else { return }
                        let rawT = timeForX(curX, width: width)
                        let freeDrag = NSEvent.modifierFlags.contains(.option)

                        switch mode {
                        case .resizeLeft(let clip, let origS, let origE):
                            let snapped = (!freeDrag && envelope != nil)
                                ? TimelineEditModel.snapTimeToQuietValley(time: rawT, envelope: envelope!, minBound: pStart, maxBound: origE - 0.08)
                                : max(pStart, min(origE - 0.08, rawT))
                            dragCurrentTime = snapped
                            let deltaMs = Int(((snapped - origS) * 1000).rounded())
                            dragDeltaLabel = String(format: "%+dms", deltaMs)
                            _ = clip
                        case .resizeRight(let clip, let origS, let origE):
                            let snapped = (!freeDrag && envelope != nil)
                                ? TimelineEditModel.snapTimeToQuietValley(time: rawT, envelope: envelope!, minBound: origS + 0.08, maxBound: pEnd)
                                : max(origS + 0.08, min(pEnd, rawT))
                            dragCurrentTime = snapped
                            let deltaMs = Int(((snapped - origE) * 1000).rounded())
                            dragDeltaLabel = String(format: "%+dms", deltaMs)
                            _ = clip
                        case .boxSelect(let anchor):
                            let clamped = max(pStart, min(pEnd, rawT))
                            dragCurrentTime = clamped
                            dragDeltaLabel = String(format: "+%.1fs 新片段", abs(clamped - anchor))
                        }
                    }
                    .onEnded { value in
                        let startX = value.startLocation.x
                        let curX = value.location.x
                        let dist = abs(curX - startX)

                        if let mode = dragMode, let curT = dragCurrentTime {
                            switch mode {
                            case .resizeLeft(let clip, _, let origE):
                                appState.updateClipBounds(
                                    chapterId: clip.chapterId,
                                    lineId: clip.lineId,
                                    takeId: clip.takeId,
                                    spanId: clip.spanId,
                                    newStart: min(curT, origE - 0.08),
                                    newEnd: origE,
                                    isLeftEdge: true,
                                    audition: true
                                )
                            case .resizeRight(let clip, let origS, _):
                                appState.updateClipBounds(
                                    chapterId: clip.chapterId,
                                    lineId: clip.lineId,
                                    takeId: clip.takeId,
                                    spanId: clip.spanId,
                                    newStart: origS,
                                    newEnd: max(origS + 0.08, curT),
                                    isLeftEdge: false,
                                    audition: true
                                )
                            case .boxSelect(let anchor):
                                let lo = min(anchor, curT)
                                let hi = max(anchor, curT)
                                if hi - lo >= 0.12 {
                                    appState.addClipByBoxSelect(
                                        chapterId: paragraph.chapterId,
                                        sessionId: paragraph.sessionId,
                                        startTime: lo,
                                        endTime: hi,
                                        paragraphLineIds: paragraph.lineIds
                                    )
                                }
                            }
                        } else if dist < 4 {
                            // Single click: set playhead & select clip
                            let clickT = timeForX(curX, width: width)
                            appState.editorPlayheadTime = clickT
                            appState.editorPlayheadSessionId = paragraph.sessionId
                            appState.selectedParagraphId = paragraph.id
                            if let clip = hitTestClip(atX: curX, width: width) {
                                appState.selectedClipSpanId = clip.spanId
                                appState.focusedLineId = clip.lineId
                            }
                            // If already playing, jump live from clicked position
                            if player.isPlaying {
                                if player.playbackMode == .raw, let url = appState.sessionURL(forSessionId: paragraph.sessionId) {
                                    player.playRawSlice(sessionId: paragraph.sessionId, url: url, startTime: clickT, endTime: pEnd, paragraphId: paragraph.id)
                                } else {
                                    appState.player.playEditedClips(
                                        clips: paragraph.clips,
                                        fromRawTime: clickT,
                                        defaultPauseMs: appState.activeProject?.polishSettings.interSentencePauseMs ?? PolishSettings().interSentencePauseMs,
                                        sessionURLProvider: { [weak appState] sid in appState?.sessionURL(forSessionId: sid) },
                                        paragraphId: paragraph.id
                                    )
                                }
                            }
                        }
                        dragMode = nil
                        dragCurrentTime = nil
                        dragDeltaLabel = nil
                    }
            )
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    if let spanId = appState.selectedClipSpanId,
                       let clip = paragraph.clips.first(where: { $0.spanId == spanId }) {
                        playSingleClip(clip)
                    }
                }
            )
            .contextMenu {
                let targetClip = (rightClickTime.flatMap { t in paragraph.clips.first { t >= $0.startTime && t <= $0.endTime } })
                    ?? appState.selectedClipSpanId.flatMap { sid in paragraph.clips.first { $0.spanId == sid } }
                if let clip = targetClip {
                    Button("试听本片段") { playSingleClip(clip) }
                    Button("试听本片段及前后原音 (±0.6s)") {
                        if let url = appState.sessionURL(forSessionId: clip.sessionId) {
                            player.playClipWithContext(sessionId: clip.sessionId, url: url, clipStart: clip.startTime, clipEnd: clip.endTime, paragraphId: paragraph.id)
                        }
                    }
                    Divider()
                    Button("从播放头处切开 (S)") {
                        appState.splitClip(chapterId: clip.chapterId, lineId: clip.lineId, takeId: clip.takeId, spanId: clip.spanId, at: appState.editorPlayheadTime)
                    }
                    if hasNextSpanInSameTake(clip) {
                        Button("与下一片段合并") {
                            appState.mergeWithNextClip(chapterId: clip.chapterId, lineId: clip.lineId, takeId: clip.takeId, spanId: clip.spanId)
                        }
                    }
                    Menu("片尾停顿") {
                        Button("无间隔 (0 ms)") { appState.setClipPauseAfter(chapterId: clip.chapterId, lineId: clip.lineId, takeId: clip.takeId, spanId: clip.spanId, pauseMs: 0) }
                        Button("标准 (默认)") { appState.setClipPauseAfter(chapterId: clip.chapterId, lineId: clip.lineId, takeId: clip.takeId, spanId: clip.spanId, pauseMs: nil) }
                        Button("稍长 (500 ms)") { appState.setClipPauseAfter(chapterId: clip.chapterId, lineId: clip.lineId, takeId: clip.takeId, spanId: clip.spanId, pauseMs: 500) }
                        Button("长停顿 (800 ms)") { appState.setClipPauseAfter(chapterId: clip.chapterId, lineId: clip.lineId, takeId: clip.takeId, spanId: clip.spanId, pauseMs: 800) }
                    }
                    if clip.canResetToAI {
                        Button("恢复 AI 原始边界") {
                            appState.resetTakeToAIBoundaries(chapterId: clip.chapterId, lineId: clip.lineId, takeId: clip.takeId)
                        }
                    }
                    Divider()
                    Button("删除片段 (⌫)", role: .destructive) {
                        appState.deleteClip(chapterId: clip.chapterId, lineId: clip.lineId, takeId: clip.takeId, spanId: clip.spanId)
                    }
                } else {
                    let t = max(pStart, min(pEnd - 0.5, rightClickTime ?? appState.editorPlayheadTime))
                    Button("从此处播放原音") {
                        if let url = appState.sessionURL(forSessionId: paragraph.sessionId) {
                            player.playRawSlice(sessionId: paragraph.sessionId, url: url, startTime: t, endTime: pEnd, paragraphId: paragraph.id)
                        }
                    }
                    Button("在此处新建 1 秒片段") {
                        appState.addClipByBoxSelect(
                            chapterId: paragraph.chapterId,
                            sessionId: paragraph.sessionId,
                            startTime: t,
                            endTime: min(pEnd, t + 1.0),
                            paragraphLineIds: paragraph.lineIds
                        )
                    }
                }
            }

            // Floating delta / box-select badge while dragging
            if let label = dragDeltaLabel, let curT = dragCurrentTime {
                let x = min(width - 52, max(44, xForTime(curT, width: width)))
                Text(label)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.78), in: Capsule())
                    .position(x: x, y: rulerHeight + 14)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .background(MiaTheme.elevated.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(MiaTheme.hairline, lineWidth: 1)
        )
    }

    private func playSingleClip(_ clip: EditableClipRef) {
        appState.player.playEditedClips(
            clips: [clip],
            fromRawTime: clip.startTime,
            defaultPauseMs: appState.activeProject?.polishSettings.interSentencePauseMs ?? PolishSettings().interSentencePauseMs,
            sessionURLProvider: { [weak appState] sid in appState?.sessionURL(forSessionId: sid) },
            paragraphId: paragraph.id,
            id: "clip-\(clip.spanId.uuidString)"
        )
    }

    private func hasNextSpanInSameTake(_ clip: EditableClipRef) -> Bool {
        let sameTake = paragraph.clips.filter { $0.takeId == clip.takeId }.sorted { $0.startTime < $1.startTime }
        guard let idx = sameTake.firstIndex(where: { $0.spanId == clip.spanId }) else { return false }
        return idx + 1 < sameTake.count
    }

    private func activePlayheadTime(in paragraph: WaveformParagraph) -> Double? {
        if player.isPlaying && player.activeSessionId == paragraph.sessionId {
            let pt = player.rawPlayheadTime
            if pt >= pStart && pt <= pEnd { return pt }
        }
        if appState.editorPlayheadSessionId == paragraph.sessionId {
            let pt = appState.editorPlayheadTime
            if pt >= pStart && pt <= pEnd { return pt }
        }
        return nil
    }

    private func previewBounds(for clip: EditableClipRef) -> (start: Double, end: Double) {
        guard let mode = dragMode, let curT = dragCurrentTime else {
            return (clip.startTime, clip.endTime)
        }
        switch mode {
        case .resizeLeft(let target, _, let origE) where target.spanId == clip.spanId:
            return (min(curT, origE - 0.08), origE)
        case .resizeRight(let target, let origS, _) where target.spanId == clip.spanId:
            return (origS, max(origS + 0.08, curT))
        default:
            return (clip.startTime, clip.endTime)
        }
    }

    private func hitTestEdge(atX x: CGFloat, width: CGFloat) -> (clip: EditableClipRef, isLeft: Bool)? {
        let tolerance: CGFloat = 7
        var best: (clip: EditableClipRef, isLeft: Bool, dist: CGFloat)?
        for clip in paragraph.clips {
            let lx = xForTime(clip.startTime, width: width)
            let rx = xForTime(clip.endTime, width: width)
            let ld = abs(x - lx)
            let rd = abs(x - rx)
            if ld <= tolerance && (best == nil || ld < best!.dist) {
                best = (clip, true, ld)
            }
            if rd <= tolerance && (best == nil || rd < best!.dist) {
                best = (clip, false, rd)
            }
        }
        return best.map { ($0.clip, $0.isLeft) }
    }

    private func hitTestClip(atX x: CGFloat, width: CGFloat) -> EditableClipRef? {
        let t = timeForX(x, width: width)
        return paragraph.clips.first { t >= $0.startTime && t <= $0.endTime }
    }

    private func xForTime(_ t: Double, width: CGFloat) -> CGFloat {
        let frac = max(0, min(1, (t - pStart) / pDur))
        return CGFloat(frac) * width
    }

    private func timeForX(_ x: CGFloat, width: CGFloat) -> Double {
        let frac = max(0, min(1, Double(x / max(1, width))))
        return pStart + frac * pDur
    }

    private func niceTickStep(duration: Double, width: CGFloat) -> Double {
        let targetTicks = max(4.0, Double(width) / 90.0)
        let raw = duration / targetTicks
        let steps: [Double] = [0.25, 0.5, 1, 2, 5, 10, 15, 30, 60]
        return steps.first { $0 >= raw } ?? 60
    }

    private func formatRulerTime(_ seconds: Double) -> String {
        let m = Int(seconds) / 60
        let s = seconds - Double(m * 60)
        if pDur < 10 {
            return String(format: "%d:%04.1f", m, s)
        }
        return String(format: "%d:%02d", m, Int(s))
    }
}
