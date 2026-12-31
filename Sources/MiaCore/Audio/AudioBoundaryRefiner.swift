import Accelerate
import Foundation

public struct AcousticEnvelope: Sendable {
    public let frameDuration: Double
    public let rms: [Float]
    public let peak: [Float]
    public let zcr: [Float]
    public let noiseFloorRMS: Float
    public let speechActiveRMS: Float
    public let speechTailRMS: Float
    public let speechTailPeak: Float
    public let duration: Double

    public var frameCount: Int { rms.count }

    public func frameIndex(for time: Double) -> Int {
        guard !rms.isEmpty else { return 0 }
        let idx = Int((time / frameDuration).rounded(.down))
        return max(0, min(rms.count - 1, idx))
    }

    public func isTailActive(frame idx: Int) -> Bool {
        guard idx >= 0 && idx < rms.count else { return false }
        return rms[idx] >= speechTailRMS || peak[idx] >= speechTailPeak
    }

    /// True for voiced speech OR quiet high-ZCR unvoiced consonants/sibilants (/s/, /sh/, /f/, /t/).
    public func isConsonantOrSpeech(frame idx: Int) -> Bool {
        guard idx >= 0 && idx < rms.count else { return false }
        if rms[idx] >= speechTailRMS || peak[idx] >= speechTailPeak {
            return true
        }
        if idx < zcr.count && zcr[idx] >= 0.16 && rms[idx] >= noiseFloorRMS * 1.15 {
            return true
        }
        return false
    }

    public func isSpeechActive(frame idx: Int) -> Bool {
        guard idx >= 0 && idx < rms.count else { return false }
        return rms[idx] >= speechActiveRMS
    }

    public static func compute(samples: [Float], sampleRate: Double, frameDuration: Double = 0.01) -> AcousticEnvelope {
        guard !samples.isEmpty, sampleRate > 0 else {
            return AcousticEnvelope(
                frameDuration: frameDuration,
                rms: [],
                peak: [],
                zcr: [],
                noiseFloorRMS: 0.002,
                speechActiveRMS: 0.010,
                speechTailRMS: 0.005,
                speechTailPeak: 0.018,
                duration: 0
            )
        }

        let frameSize = max(1, Int((sampleRate * frameDuration).rounded()))
        let count = (samples.count + frameSize - 1) / frameSize
        var rmsArr = [Float](repeating: 0, count: count)
        var peakArr = [Float](repeating: 0, count: count)
        var zcrArr = [Float](repeating: 0, count: count)

        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<count {
                let start = i * frameSize
                let len = min(frameSize, samples.count - start)
                var r: Float = 0
                var p: Float = 0
                vDSP_rmsqv(base + start, 1, &r, vDSP_Length(len))
                vDSP_maxmgv(base + start, 1, &p, vDSP_Length(len))
                rmsArr[i] = r
                peakArr[i] = p
                if len >= 2 {
                    var crossings = 0
                    var prev = base[start]
                    for j in 1..<len {
                        let cur = base[start + j]
                        if (prev >= 0 && cur < 0) || (prev < 0 && cur >= 0) {
                            crossings += 1
                        }
                        prev = cur
                    }
                    zcrArr[i] = Float(crossings) / Float(len - 1)
                }
            }
        }

        let nonZero = rmsArr.filter { $0 > 1e-6 }.sorted()
        let rawFloor: Float
        if nonZero.isEmpty || Double(nonZero.count) < Double(rmsArr.count) * 0.85 {
            rawFloor = 0.002
        } else {
            let idx = max(0, min(nonZero.count - 1, Int(Double(nonZero.count) * 0.12)))
            rawFloor = nonZero[idx]
        }
        let noiseFloor = min(0.015, rawFloor)

        return AcousticEnvelope(
            frameDuration: frameDuration,
            rms: rmsArr,
            peak: peakArr,
            zcr: zcrArr,
            noiseFloorRMS: noiseFloor,
            speechActiveRMS: max(0.010, noiseFloor * 3.5),
            speechTailRMS: max(0.0035, noiseFloor * 1.65),
            speechTailPeak: max(0.014, noiseFloor * 4.2),
            duration: Double(samples.count) / sampleRate
        )
    }
}

public enum AudioBoundaryRefiner {
    /// Snaps every span of every Take to true acoustic silence valleys in the 48kHz recording,
    /// preserves quiet trailing sibilants (/s/) without bridging into breaths or neighboring words,
    /// and trims isolated leading inhale breaths.
    public static func refineProject(
        _ project: inout Project,
        sessionURLProvider: (RecordingSession) -> URL
    ) {
        let sessionMap = Dictionary(uniqueKeysWithValues: project.sessions.map { ($0.id, $0) })

        for (sessionId, session) in sessionMap {
            let url = sessionURLProvider(session)
            guard let buf = try? AudioDSP.readMonoFloatSamples(from: url), !buf.samples.isEmpty else {
                continue
            }
            let env = AcousticEnvelope.compute(samples: buf.samples, sampleRate: buf.sampleRate, frameDuration: 0.01)
            refineSessionTakes(in: &project, sessionId: sessionId, envelope: env)
        }
    }

    private struct SpanRef {
        let ci: Int
        let li: Int
        let ti: Int
        let si: Int? // nil when single-span stored on trimStart/trimEnd
        let origStart: Double
        let origEnd: Double
        let missingFirst: Bool
        let missingLast: Bool
        let hardMaxEnd: Double?
    }

    public static func refineSessionTakes(
        in project: inout Project,
        sessionId: UUID,
        envelope: AcousticEnvelope
    ) {
        guard envelope.frameCount > 0 else { return }

        // Gather references to ALL spans of ALL takes belonging to this session, sorted chronologically.
        // Refine SELECTED takes against each other FIRST so discarded/unselected retakes
        // can NEVER steal boundaries or clip the start/end of the final chosen take!
        var selectedRefs: [SpanRef] = []
        var unselectedRefs: [SpanRef] = []
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                let line = project.chapters[ci].lines[li]
                let selId = line.selectedTake?.id
                let refTokens = line.isNoteOnly || line.isAdLib ? [] : BilingualText.tokenize(line.spokenText)
                for ti in line.takes.indices {
                    let take = line.takes[ti]
                    guard take.sessionId == sessionId else { continue }
                    let isSelected = (take.id == selId) && !line.isExcluded && !line.isNoteOnly
                    let covered = refTokens.isEmpty ? Set<Int>() : ScriptAligner.coveredRefIndices(of: take, refTokens: refTokens)
                    let missFirst = !refTokens.isEmpty && !covered.contains(0)
                    let missLast = !refTokens.isEmpty && !covered.contains(refTokens.count - 1)
                    let target: (SpanRef) -> Void = { r in
                        if isSelected { selectedRefs.append(r) } else { unselectedRefs.append(r) }
                    }
                    if take.spans.isEmpty {
                        target(SpanRef(ci: ci, li: li, ti: ti, si: nil, origStart: take.trimStart, origEnd: take.trimEnd, missingFirst: missFirst, missingLast: missLast, hardMaxEnd: take.hardMaxEnd))
                    } else {
                        for si in take.spans.indices {
                            let sp = take.spans[si]
                            let spMissFirst = (si == 0) && missFirst
                            let spMissLast = (si == take.spans.count - 1) && missLast
                            let spHardMax = (si == take.spans.count - 1) ? take.hardMaxEnd : nil
                            target(SpanRef(ci: ci, li: li, ti: ti, si: si, origStart: sp.startTime, origEnd: sp.endTime, missingFirst: spMissFirst, missingLast: spMissLast, hardMaxEnd: spHardMax))
                        }
                    }
                }
            }
        }
        guard !selectedRefs.isEmpty || !unselectedRefs.isEmpty else { return }

        refineSpanGroup(&project, refs: selectedRefs, envelope: envelope)
        refineSpanGroup(&project, refs: unselectedRefs, envelope: envelope)
    }

    private static func refineSpanGroup(
        _ project: inout Project,
        refs inputRefs: [SpanRef],
        envelope: AcousticEnvelope
    ) {
        guard !inputRefs.isEmpty else { return }
        var refs = inputRefs
        refs.sort { a, b in
            if a.origStart == b.origStart { return a.origEnd < b.origEnd }
            return a.origStart < b.origStart
        }

        var refinedBounds = [(start: Double, end: Double)](repeating: (0, 0), count: refs.count)
        let fd = envelope.frameDuration

        for i in refs.indices {
            let cur = refs[i]
            let prevEnd: Double = (i > 0) ? max(0, refinedBounds[i - 1].end) : 0.0
            let nextStart: Double = (i + 1 < refs.count) ? refs[i + 1].origStart : envelope.duration

            // Hard non-overlap bounds
            let hardPrevLimit: Double
            if i > 0 {
                if cur.origStart >= prevEnd + 0.03 {
                    hardPrevLimit = prevEnd + 0.015
                } else {
                    hardPrevLimit = max(0, min(cur.origStart, prevEnd))
                }
            } else {
                hardPrevLimit = 0.0
            }

            var hardNextLimit: Double
            if i + 1 < refs.count {
                if nextStart > cur.origEnd + 0.12 {
                    let rawNext = nextStart - 0.03
                    let searchLo = envelope.frameIndex(for: cur.origEnd + 0.03)
                    let searchHi = envelope.frameIndex(for: nextStart - 0.02)
                    if searchHi > searchLo {
                        var valleyFrame = searchHi
                        var minEnergy = Float.greatestFiniteMagnitude
                        for f in searchLo...searchHi {
                            if envelope.rms[f] < minEnergy {
                                minEnergy = envelope.rms[f]
                                valleyFrame = f
                            }
                        }
                        if minEnergy < envelope.speechTailRMS {
                            var quietBeforeNext = searchHi
                            while quietBeforeNext > searchLo && envelope.isConsonantOrSpeech(frame: quietBeforeNext) {
                                quietBeforeNext -= 1
                            }
                            hardNextLimit = min(rawNext, Double(quietBeforeNext + 1) * fd)
                        } else {
                            hardNextLimit = min(rawNext, Double(valleyFrame + 1) * fd)
                        }
                    } else {
                        hardNextLimit = rawNext
                    }
                } else {
                    // Tightly touching or slightly overlapping -> split at minimum-energy valley
                    let searchLo = envelope.frameIndex(for: max(cur.origStart + 0.08, nextStart - 0.22))
                    let searchHi = envelope.frameIndex(for: min(envelope.duration, nextStart + 0.08))
                    if searchHi > searchLo {
                        var valleyFrame = searchLo
                        var minEnergy = Float.greatestFiniteMagnitude
                        for f in searchLo...searchHi {
                            if envelope.rms[f] < minEnergy {
                                minEnergy = envelope.rms[f]
                                valleyFrame = f
                            }
                        }
                        hardNextLimit = max(cur.origStart + 0.08, Double(valleyFrame + 1) * fd)
                    } else {
                        hardNextLimit = max(cur.origStart + 0.08, nextStart - 0.015)
                    }
                }
            } else {
                hardNextLimit = envelope.duration
            }

            // Strictly enforce raw-word ceiling so a take never expands into an immediately following discarded word!
            if let hMax = cur.hardMaxEnd, hMax > cur.origStart + 0.08 {
                hardNextLimit = min(hardNextLimit, hMax)
            }

            // --- Refine END: follow active syllable/sibilant ONLY (allow <= 80ms plosive stop closure; NEVER bridge >= 110ms gap!) ---
            let origEndFrame = envelope.frameIndex(for: cur.origEnd)
            let maxEndTime = min(envelope.duration, cur.origEnd + 0.65, hardNextLimit)
            let maxEndFrame = max(origEndFrame, envelope.frameIndex(for: maxEndTime))

            var lastActiveFrame = origEndFrame
            var quietRun = 0
            let maxPlosiveGapFrames = Int((0.11 / fd).rounded()) // 110ms stop closure; stops strictly before 120ms+ gaps / breaths

            if envelope.isConsonantOrSpeech(frame: origEndFrame) {
                for f in origEndFrame...maxEndFrame {
                    if envelope.isConsonantOrSpeech(frame: f) {
                        lastActiveFrame = f
                        quietRun = 0
                    } else {
                        quietRun += 1
                        if quietRun > maxPlosiveGapFrames {
                            break
                        }
                    }
                }
            } else {
                // If already slightly in silence, check up to 50ms forward for an immediate attached trailing /s/ burst
                let sibLookEnd = min(maxEndFrame, origEndFrame + 5)
                var foundImmediate = false
                if sibLookEnd > origEndFrame {
                    for f in origEndFrame...sibLookEnd {
                        if envelope.isConsonantOrSpeech(frame: f) {
                            // Ensure it's a short consonant/sibilant, not a distant new word
                            foundImmediate = true
                            lastActiveFrame = f
                            quietRun = 0
                            for g in f...maxEndFrame {
                                if envelope.isConsonantOrSpeech(frame: g) {
                                    lastActiveFrame = g
                                    quietRun = 0
                                } else {
                                    quietRun += 1
                                    if quietRun > maxPlosiveGapFrames { break }
                                }
                            }
                            break
                        }
                    }
                }
                if !foundImmediate {
                    // Trim excessive trailing dead silence (> 0.16s) cleanly back to decay tail
                    var back = origEndFrame
                    let minBack = envelope.frameIndex(for: max(cur.origStart + 0.08, cur.origEnd - 0.50))
                    while back > minBack && !envelope.isConsonantOrSpeech(frame: back) {
                        back -= 1
                    }
                    if origEndFrame - back > Int((0.16 / fd).rounded()) {
                        lastActiveFrame = back
                    } else {
                        lastActiveFrame = max(minBack, back)
                    }
                }
            }

            var refinedEnd: Double
            if envelope.isConsonantOrSpeech(frame: lastActiveFrame) {
                // Check if origEndFrame landed inside an isolated breath after >= 120ms silence
                var endAnchor = lastActiveFrame
                let scanFloorEnd = envelope.frameIndex(for: max(cur.origStart + 0.08, cur.origEnd - 0.80))
                if endAnchor > scanFloorEnd {
                    var bStart = endAnchor
                    while bStart > scanFloorEnd && envelope.isConsonantOrSpeech(frame: bStart - 1) { bStart -= 1 }
                    if endAnchor - bStart >= 10 && endAnchor - bStart <= 48 && bStart > scanFloorEnd + 12 {
                        var gapStart = bStart
                        while gapStart > scanFloorEnd && !envelope.isConsonantOrSpeech(frame: gapStart - 1) { gapStart -= 1 }
                        if bStart - gapStart >= 12 {
                            // Verify it's truly a quiet inhale breath (low RMS, breath ZCR) and NOT a real syllable
                            var bMaxRMS: Float = 0, bZCRSum: Float = 0
                            for f in bStart...endAnchor {
                                bMaxRMS = max(bMaxRMS, envelope.rms[f])
                                bZCRSum += envelope.zcr[f]
                            }
                            let bMeanZCR = bZCRSum / Float(max(1, endAnchor - bStart + 1))
                            let speechSamples = (scanFloorEnd..<gapStart).map { envelope.rms[$0] }.filter { $0 >= envelope.speechTailRMS }.sorted()
                            let localRef = speechSamples.isEmpty ? envelope.speechActiveRMS : speechSamples[Int(Double(speechSamples.count) * 0.70)]
                            if bMaxRMS < 0.25 * localRef && bMeanZCR >= 0.075 && bMeanZCR <= 0.19 {
                                endAnchor = max(scanFloorEnd, gapStart - 1)
                            }
                        }
                    }
                }
                refinedEnd = min(hardNextLimit, max(cur.origStart + 0.08, Double(endAnchor + 1) * fd + 0.095))
            } else {
                refinedEnd = min(hardNextLimit, max(cur.origStart + 0.08, cur.origEnd))
            }

            // --- Refine START: max 350ms continuous mid-syllable/nasal walk-back + 60ms attached-consonant lookback ---
            let origStartFrame = envelope.frameIndex(for: cur.origStart)
            var refinedStart = max(hardPrevLimit, cur.origStart)

            var startSeedFrame = origStartFrame
            if !envelope.isConsonantOrSpeech(frame: startSeedFrame) {
                let lookBackLo = envelope.frameIndex(for: max(hardPrevLimit, cur.origStart - 0.06))
                var probe = startSeedFrame
                while probe > lookBackLo {
                    probe -= 1
                    if envelope.isConsonantOrSpeech(frame: probe) && (startSeedFrame - probe) <= 4 {
                        startSeedFrame = probe
                        break
                    }
                }
            }

            if envelope.isConsonantOrSpeech(frame: startSeedFrame) {
                let minStartFrame = envelope.frameIndex(for: max(hardPrevLimit, cur.origStart - 0.35))
                var cursor = startSeedFrame
                var quietBack = 0
                var firstActive = startSeedFrame
                while cursor > minStartFrame {
                    cursor -= 1
                    if envelope.isConsonantOrSpeech(frame: cursor) {
                        firstActive = cursor
                        quietBack = 0
                    } else {
                        quietBack += 1
                        if quietBack >= 3 { // 30ms clean silence stops backward expansion immediately
                            break
                        }
                    }
                }
                refinedStart = max(hardPrevLimit, Double(firstActive) * fd - 0.065)
            } else {
                // Trim excessive leading dead silence (> 0.10s) down to 0.065s pre-roll
                let scanMax = min(envelope.frameIndex(for: refinedEnd - 0.08), origStartFrame + 55)
                if scanMax > origStartFrame {
                    var onset = origStartFrame
                    while onset < scanMax && !envelope.isConsonantOrSpeech(frame: onset) {
                        onset += 1
                    }
                    if onset - origStartFrame > 10 && onset < scanMax {
                        refinedStart = max(hardPrevLimit, Double(onset) * fd - 0.065)
                    }
                }
            }

            // --- Acoustic Speech-Island Rescue for Unmatched Leading / Trailing Script Tokens ---
            let baseStartFrame = envelope.frameIndex(for: refinedStart)
            let baseEndFrame = envelope.frameIndex(for: refinedEnd)
            let baseSpeechSamples = (baseStartFrame..<max(baseStartFrame, baseEndFrame)).map { envelope.rms[$0] }.filter { $0 >= envelope.speechTailRMS }.sorted()
            let baseTakeSpeechRMS = baseSpeechSamples.isEmpty ? envelope.speechActiveRMS : baseSpeechSamples[Int(Double(baseSpeechSamples.count) * 0.70)]
            let rescueMinRMS = max(envelope.speechActiveRMS, 0.25 * baseTakeSpeechRMS)

            if cur.missingLast {
                let scanStart = baseEndFrame + 1
                let scanLimit = envelope.frameIndex(for: min(hardNextLimit, refinedEnd + 0.90))
                let maxGapFrames = Int((0.42 / fd).rounded())
                if scanLimit > scanStart {
                    var f = scanStart
                    while f <= scanLimit && !envelope.isConsonantOrSpeech(frame: f) { f += 1 }
                    if f <= scanLimit && (f - scanStart) <= maxGapFrames {
                        var islandEnd = f
                        var maxIslandRMS: Float = 0
                        var q = 0
                        while islandEnd <= scanLimit {
                            if envelope.isConsonantOrSpeech(frame: islandEnd) {
                                maxIslandRMS = max(maxIslandRMS, envelope.rms[islandEnd])
                                q = 0
                                islandEnd += 1
                            } else {
                                q += 1
                                if q > maxPlosiveGapFrames { break }
                                islandEnd += 1
                            }
                        }
                        let actualEnd = max(f, islandEnd - q)
                        if actualEnd - f >= 7 && maxIslandRMS >= rescueMinRMS {
                            refinedEnd = min(hardNextLimit, Double(actualEnd + 1) * fd + 0.095)
                        }
                    }
                }
            }

            if cur.missingFirst {
                let scanHi = baseStartFrame - 1
                let scanLo = envelope.frameIndex(for: max(hardPrevLimit, refinedStart - 0.90))
                let maxGapFrames = Int((0.42 / fd).rounded())
                if scanHi > scanLo {
                    var f = scanHi
                    while f >= scanLo && !envelope.isConsonantOrSpeech(frame: f) { f -= 1 }
                    if f >= scanLo && (scanHi - f) <= maxGapFrames {
                        var islandStart = f
                        var maxIslandRMS: Float = 0
                        var q = 0
                        while islandStart >= scanLo {
                            if envelope.isConsonantOrSpeech(frame: islandStart) {
                                maxIslandRMS = max(maxIslandRMS, envelope.rms[islandStart])
                                q = 0
                                islandStart -= 1
                            } else {
                                q += 1
                                if q > maxPlosiveGapFrames { break }
                                islandStart -= 1
                            }
                        }
                        let actualStart = min(f, islandStart + q)
                        if f - actualStart >= 7 && maxIslandRMS >= rescueMinRMS {
                            refinedStart = max(hardPrevLimit, Double(actualStart) * fd - 0.065)
                        }
                    }
                }
            }

            // --- Strict Isolated Leading Inhale-Breath Trimmer ---
            // Hard-cuts ONLY unmistakable isolated quiet inhale breaths (140–450ms, RMS < 16%, ZCR 0.09–0.18, >= 60ms gap);
            // closer/attached breaths are smoothly ducked without cutting by AudioDSP.attenuateBoundaryBreaths.
            let spanStartFrame = envelope.frameIndex(for: refinedStart)
            let spanEndFrame = envelope.frameIndex(for: refinedEnd)
            if spanEndFrame - spanStartFrame > 70 {
                let speechRMSValues = (spanStartFrame..<spanEndFrame).map { envelope.rms[$0] }.filter { $0 >= envelope.speechTailRMS }.sorted()
                if !speechRMSValues.isEmpty {
                    let takeSpeechRMS = speechRMSValues[Int(Double(speechRMSValues.count) * 0.70)]
                    if !cur.missingFirst {
                        let scanEnd = min(spanEndFrame - 20, spanStartFrame + 75) // first 0.75s
                        var bStart = spanStartFrame
                        while bStart < scanEnd && !envelope.isConsonantOrSpeech(frame: bStart) { bStart += 1 }
                        if bStart < scanEnd {
                            var bEnd = bStart
                            while bEnd < scanEnd && envelope.isConsonantOrSpeech(frame: bEnd) { bEnd += 1 }
                            let burstDurFrames = bEnd - bStart
                            if burstDurFrames >= 14 && burstDurFrames <= 45 {
                                var maxBurstRMS: Float = 0
                                var zcrSum: Float = 0
                                for f in bStart..<bEnd {
                                    maxBurstRMS = max(maxBurstRMS, envelope.rms[f])
                                    zcrSum += envelope.zcr[f]
                                }
                                let meanBurstZCR = zcrSum / Float(max(1, burstDurFrames))
                                if maxBurstRMS < 0.16 * takeSpeechRMS && meanBurstZCR >= 0.09 && meanBurstZCR <= 0.18 {
                                    // Check for >= 60ms quiet valley before real speech onset
                                    var vEnd = bEnd
                                    let maxValleyScan = min(spanEndFrame - 10, bEnd + 25)
                                    while vEnd < maxValleyScan && !envelope.isConsonantOrSpeech(frame: vEnd) {
                                        vEnd += 1
                                    }
                                    let valleyFrames = vEnd - bEnd
                                    if valleyFrames >= 6 && vEnd < maxValleyScan {
                                        var nextPeak: Float = 0
                                        for f in vEnd..<min(spanEndFrame, vEnd + 20) {
                                            nextPeak = max(nextPeak, envelope.rms[f])
                                        }
                                        if nextPeak >= 0.35 * takeSpeechRMS {
                                            refinedStart = max(hardPrevLimit, Double(vEnd) * fd - 0.065)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // --- Symmetric Strict Trailing Inhale-Breath Trimmer ---
                    let trailStartFrame = envelope.frameIndex(for: refinedStart)
                    let trailEndFrame = envelope.frameIndex(for: refinedEnd)
                    if !cur.missingLast && trailEndFrame - trailStartFrame > 70 {
                        let scanFloor = max(trailStartFrame + 20, trailEndFrame - 65)
                        var tEnd = trailEndFrame
                        while tEnd > scanFloor && !envelope.isConsonantOrSpeech(frame: tEnd - 1) { tEnd -= 1 }
                        if tEnd > scanFloor {
                            var tStart = tEnd
                            while tStart > scanFloor && envelope.isConsonantOrSpeech(frame: tStart - 1) { tStart -= 1 }
                            let tDur = tEnd - tStart
                            if tDur >= 14 && tDur <= 45 {
                                var maxTRMS: Float = 0
                                var tZCRSum: Float = 0
                                for f in tStart..<tEnd {
                                    maxTRMS = max(maxTRMS, envelope.rms[f])
                                    tZCRSum += envelope.zcr[f]
                                }
                                let meanTZCR = tZCRSum / Float(max(1, tDur))
                                if maxTRMS < 0.16 * takeSpeechRMS && meanTZCR >= 0.09 && meanTZCR <= 0.18 {
                                    var vStart = tStart
                                    let minValleyScan = max(trailStartFrame + 10, tStart - 25)
                                    while vStart > minValleyScan && !envelope.isConsonantOrSpeech(frame: vStart - 1) {
                                        vStart -= 1
                                    }
                                    let valleyFrames = tStart - vStart
                                    if valleyFrames >= 6 && vStart > minValleyScan {
                                        let lastSpeechFrame = vStart - 1
                                        var prevPeak: Float = 0
                                        for f in max(trailStartFrame, lastSpeechFrame - 20)...lastSpeechFrame {
                                            prevPeak = max(prevPeak, envelope.rms[f])
                                        }
                                        if prevPeak >= 0.35 * takeSpeechRMS {
                                            refinedEnd = max(refinedStart + 0.08, Double(lastSpeechFrame + 1) * fd + 0.095)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Tight-boundary valley snap: if clamped right against a discarded next word's onset,
            // pull back to the nearest quiet valley within the preceding 160ms instead of clipping mid-syllable.
            if let hMax = cur.hardMaxEnd,
               refinedEnd >= hMax - 0.025,
               envelope.isConsonantOrSpeech(frame: envelope.frameIndex(for: refinedEnd)) {
                let vLo = envelope.frameIndex(for: max(cur.origStart + 0.08, hMax - 0.16))
                let vHi = envelope.frameIndex(for: min(envelope.duration, hMax))
                if vHi > vLo {
                    var bestFrame = vHi
                    var minEnergy = Float.greatestFiniteMagnitude
                    for f in vLo...vHi {
                        if envelope.rms[f] < minEnergy {
                            minEnergy = envelope.rms[f]
                            bestFrame = f
                        }
                    }
                    if minEnergy < envelope.speechActiveRMS {
                        refinedEnd = max(cur.origStart + 0.08, Double(bestFrame + 1) * fd + 0.02)
                    }
                }
            }

            refinedStart = max(hardPrevLimit, min(refinedStart, max(hardPrevLimit, refinedEnd - 0.08)))
            refinedBounds[i] = (refinedStart, max(refinedStart + 0.08, refinedEnd))
        }

        // Write refined boundaries back to project (handling both single-span and multi-span takes)
        for (i, ref) in refs.enumerated() {
            let b = refinedBounds[i]
            var take = project.chapters[ref.ci].lines[ref.li].takes[ref.ti]
            if let si = ref.si, si < take.spans.count {
                take.spans[si].startTime = b.start
                take.spans[si].endTime = b.end
                take.trimStart = take.spans.map(\.startTime).min() ?? b.start
                take.trimEnd = take.spans.map(\.endTime).max() ?? b.end
                take.startTime = min(take.startTime, take.trimStart)
                take.endTime = max(take.endTime, take.trimEnd)
            } else {
                take.startTime = min(take.startTime, b.start)
                take.endTime = max(take.endTime, b.end)
                take.trimStart = b.start
                take.trimEnd = b.end
                if !take.words.isEmpty {
                    let lastIdx = take.words.count - 1
                    if b.end > take.words[lastIdx].endTime {
                        take.words[lastIdx].endTime = b.end
                    }
                    if b.start < take.words[0].startTime {
                        take.words[0].startTime = b.start
                    }
                }
            }
            project.chapters[ref.ci].lines[ref.li].takes[ref.ti] = take
        }
    }
}
