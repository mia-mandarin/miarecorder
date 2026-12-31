import AVFoundation
import Accelerate
import Foundation

public enum AudioDSPError: LocalizedError {
    case invalidAudioFile(String)
    case emptyAudio

    public var errorDescription: String? {
        switch self {
        case .invalidAudioFile(let msg): return "音频文件无效：\(msg)"
        case .emptyAudio: return "音频数据为空"
        }
    }
}

public struct AudioBufferData: Sendable {
    public var samples: [Float]
    public var sampleRate: Double

    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }

    public var duration: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(samples.count) / sampleRate
    }
}

public enum AudioDSP {
    public static func readMonoFloatSamples(from url: URL) throws -> AudioBufferData {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0 else {
            return AudioBufferData(samples: [], sampleRate: format.sampleRate)
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw AudioDSPError.invalidAudioFile("无法分配读取缓冲区")
        }
        try file.read(into: buffer)
        guard let channelData = buffer.floatChannelData else {
            throw AudioDSPError.invalidAudioFile("无法读取浮点采样数据")
        }

        let frames = Int(buffer.frameLength)
        let channels = Int(format.channelCount)
        if channels == 1 {
            let samples = Array(UnsafeBufferPointer(start: channelData[0], count: frames))
            return AudioBufferData(samples: samples, sampleRate: format.sampleRate)
        }

        // Downmix to mono
        var mono = [Float](repeating: 0, count: frames)
        let scale = 1.0 / Float(channels)
        for ch in 0..<channels {
            vDSP_vsma(channelData[ch], 1, [scale], mono, 1, &mono, 1, vDSP_Length(frames))
        }
        return AudioBufferData(samples: mono, sampleRate: format.sampleRate)
    }

    public static func readSlice(from url: URL, startTime: Double, endTime: Double) throws -> AudioBufferData {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let sr = format.sampleRate
        let totalFrames = file.length
        let startFrame = max(0, min(totalFrames, AVAudioFramePosition(startTime * sr)))
        let endFrame = max(startFrame, min(totalFrames, AVAudioFramePosition(endTime * sr)))
        let count = AVAudioFrameCount(endFrame - startFrame)
        guard count > 0 else {
            return AudioBufferData(samples: [], sampleRate: sr)
        }

        file.framePosition = startFrame
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
            throw AudioDSPError.invalidAudioFile("无法分配切片缓冲区")
        }
        try file.read(into: buffer, frameCount: count)
        guard let channelData = buffer.floatChannelData else {
            throw AudioDSPError.invalidAudioFile("无法读取采样数据")
        }

        let frames = Int(buffer.frameLength)
        let channels = Int(format.channelCount)
        if channels == 1 {
            return AudioBufferData(
                samples: Array(UnsafeBufferPointer(start: channelData[0], count: frames)),
                sampleRate: sr
            )
        }
        var mono = [Float](repeating: 0, count: frames)
        let scale = 1.0 / Float(channels)
        for ch in 0..<channels {
            vDSP_vsma(channelData[ch], 1, [scale], mono, 1, &mono, 1, vDSP_Length(frames))
        }
        return AudioBufferData(samples: mono, sampleRate: sr)
    }

    public static func writeMonoWAV(samples: [Float], sampleRate: Double, to url: URL, bitDepth: Int = 24) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }

        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunkSize = 65536
        var offset = 0
        let format = file.processingFormat
        while offset < samples.count {
            let count = min(chunkSize, samples.count - offset)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
                throw AudioDSPError.invalidAudioFile("无法分配写入缓冲区")
            }
            buffer.frameLength = AVAudioFrameCount(count)
            if let dst = buffer.floatChannelData?[0] {
                samples.withUnsafeBufferPointer { src in
                    dst.update(from: src.baseAddress! + offset, count: count)
                }
            }
            try file.write(from: buffer)
            offset += count
        }
    }

    /// 2nd-order Butterworth high-pass biquad filter (removes desk/AC rumble).
    public static func applyHighPassFilter(samples: [Float], sampleRate: Double, cutoffHz: Double = 80.0) -> [Float] {
        guard samples.count > 4, sampleRate > cutoffHz * 2.5 else { return samples }
        let omega = 2.0 * Double.pi * cutoffHz / sampleRate
        let cosW = cos(omega)
        let sinW = sin(omega)
        let alpha = sinW / sqrt(2.0) // Q = 0.7071

        let b0 = (1.0 + cosW) * 0.5
        let b1 = -(1.0 + cosW)
        let b2 = (1.0 + cosW) * 0.5
        let a0 = 1.0 + alpha
        let a1 = -2.0 * cosW
        let a2 = 1.0 - alpha

        let coeffs: [Double] = [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
        return applyBiquad(samples: samples, coeffs: coeffs)
    }

    /// Computes zero-crossing rate in [0, 1] over a slice of samples.
    public static func zeroCrossingRate(of samples: [Float], start: Int = 0, count: Int? = nil) -> Float {
        let len = count ?? (samples.count - start)
        guard len >= 2, start >= 0, start + len <= samples.count else { return 0 }
        var crossings = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var prev = base[start]
            for i in 1..<len {
                let curr = base[start + i]
                if (prev >= 0 && curr < 0) || (prev < 0 && curr >= 0) {
                    crossings += 1
                }
                prev = curr
            }
        }
        return Float(crossings) / Float(len - 1)
    }

    /// Gentle adaptive noise attenuation targeting low-ZCR stationary room hiss while strictly
    /// preserving quiet high-ZCR consonants and trailing sibilants (/s/, /sh/, /f/, /t/).
    public static func applyLightDenoise(samples: [Float], sampleRate: Double, noiseFloorRMS: Float? = nil) -> [Float] {
        guard !samples.isEmpty else { return samples }
        let frameSize = max(128, Int(sampleRate * 0.02)) // 20ms frames
        let floor = noiseFloorRMS ?? estimateNoiseFloorRMS(samples: samples, frameSize: frameSize)
        guard floor > 1e-6 else { return samples }

        let gateThreshold = floor * 2.0
        let kneeHigh = floor * 3.8
        let minGain: Float = 0.55 // gentle ~5dB attenuation, smooth room-tone floor with zero pumping
        let sibilantZCR: Float = 0.20 // real /s/ is 0.25-0.45; inhale breaths are 0.08-0.15

        var output = samples
        var prevGain: Float = 1.0
        let attackAlpha: Float = 0.70 // nearly instant open for consonants/sibilants
        let releaseAlpha: Float = 0.08 // smooth close to avoid pumping

        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + frameSize)
            let count = end - offset
            var rms: Float = 0
            samples.withUnsafeBufferPointer { buf in
                vDSP_rmsqv(buf.baseAddress! + offset, 1, &rms, vDSP_Length(count))
            }
            let zcr = zeroCrossingRate(of: samples, start: offset, count: count)

            let targetGain: Float
            if zcr >= sibilantZCR {
                // High-ZCR frame likely contains unvoiced consonant/sibilant — never duck it!
                targetGain = 1.0
            } else if rms <= gateThreshold {
                targetGain = minGain
            } else if rms >= kneeHigh {
                targetGain = 1.0
            } else {
                let t = (rms - gateThreshold) / (kneeHigh - gateThreshold)
                let smooth = t * t * (3.0 - 2.0 * t)
                targetGain = minGain + (1.0 - minGain) * smooth
            }

            let stepAlpha = targetGain > prevGain ? attackAlpha : releaseAlpha
            let smoothedGain = prevGain + stepAlpha * (targetGain - prevGain)

            // Linear ramp across the frame to avoid step discontinuities
            let delta = (smoothedGain - prevGain) / Float(max(1, count))
            for i in 0..<count {
                output[offset + i] *= (prevGain + delta * Float(i))
            }
            prevGain = smoothedGain
            offset = end
        }
        return output
    }

    public static func estimateNoiseFloorRMS(samples: [Float], frameSize: Int = 960) -> Float {
        guard samples.count >= frameSize else { return rms(of: samples) }
        var frameRMS: [Float] = []
        frameRMS.reserveCapacity(samples.count / frameSize)
        var offset = 0
        while offset + frameSize <= samples.count {
            var r: Float = 0
            samples.withUnsafeBufferPointer { buf in
                vDSP_rmsqv(buf.baseAddress! + offset, 1, &r, vDSP_Length(frameSize))
            }
            if r > 1e-7 {
                frameRMS.append(r)
            }
            offset += frameSize
        }
        guard !frameRMS.isEmpty else { return 0 }
        frameRMS.sort()
        let idx = max(0, min(frameRMS.count - 1, Int(Double(frameRMS.count) * 0.12)))
        return frameRMS[idx]
    }

    public static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var result: Float = 0
        vDSP_rmsqv(samples, 1, &result, vDSP_Length(samples.count))
        return result
    }

    public static func peak(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var result: Float = 0
        vDSP_maxmgv(samples, 1, &result, vDSP_Length(samples.count))
        return result
    }

    public static func clippingRatio(of samples: [Float], threshold: Float = 0.98) -> Double {
        guard !samples.isEmpty else { return 0 }
        var clipped = 0
        for s in samples {
            if abs(s) >= threshold {
                clipped += 1
            }
        }
        return Double(clipped) / Double(samples.count)
    }

    /// Equal-power edge fade for click-free splices.
    public static func applyEdgeFades(_ samples: inout [Float], fadeSamples: Int) {
        let count = samples.count
        guard count > 2, fadeSamples > 0 else { return }
        let f = min(fadeSamples, count / 2)
        let denom = Float(max(1, f - 1))
        for i in 0..<f {
            let phase = (Float(i) / denom) * (.pi * 0.5)
            let fadeIn = sin(phase)
            samples[i] *= fadeIn
            samples[count - 1 - i] *= fadeIn
        }
    }

    /// Asymmetric equal-power edge fade (short smooth attack, slightly longer natural decay release).
    public static func applyAsymmetricEdgeFades(_ samples: inout [Float], fadeInSamples: Int, fadeOutSamples: Int) {
        let count = samples.count
        guard count > 2 else { return }
        let fIn = min(max(0, fadeInSamples), count / 2)
        let fOut = min(max(0, fadeOutSamples), count / 2)
        if fIn > 0 {
            let denom = Float(max(1, fIn - 1))
            for i in 0..<fIn {
                samples[i] *= sin((Float(i) / denom) * (.pi * 0.5))
            }
        }
        if fOut > 0 {
            let denom = Float(max(1, fOut - 1))
            for i in 0..<fOut {
                samples[count - 1 - i] *= sin((Float(i) / denom) * (.pi * 0.5))
            }
        }
    }

    /// Fades the edges of one exact clip. Playback and export both use this, so what is previewed is what is exported.
    public static func fadeClipEdges(_ samples: inout [Float], sampleRate: Double) {
        applyAsymmetricEdgeFades(
            &samples,
            fadeInSamples: min(samples.count / 2, max(16, Int(sampleRate * 0.012))),
            fadeOutSamples: min(samples.count / 2, max(16, Int(sampleRate * 0.022)))
        )
    }

    /// Plain silence for a pause between clips; nothing is ever synthesized from the recording to fill it.
    public static func silence(ms: Int, sampleRate: Double) -> [Float] {
        [Float](repeating: 0, count: max(0, Int(sampleRate * Double(ms) / 1000.0)))
    }

    /// Smoothly attenuates attached inhale/exhale breaths inside the leading/trailing 450ms of a span
    /// by -10 dB with 30ms cosine ramps. Strictly protects voiced speech and high-ZCR /s/ sibilants (ZCR >= 0.20).
    public static func attenuateBoundaryBreaths(
        _ samples: inout [Float],
        sampleRate: Double,
        localFloor: Float
    ) {
        let minLen = Int(sampleRate * 0.65)
        guard samples.count >= minLen, sampleRate > 0 else { return }

        let frameSize = max(64, Int(sampleRate * 0.01)) // 10ms
        let frameCount = samples.count / frameSize
        guard frameCount >= 20 else { return }

        var frameRMS = [Float](repeating: 0, count: frameCount)
        var frameZCR = [Float](repeating: 0, count: frameCount)
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<frameCount {
                let start = i * frameSize
                var r: Float = 0
                vDSP_rmsqv(base + start, 1, &r, vDSP_Length(frameSize))
                frameRMS[i] = r
                frameZCR[i] = zeroCrossingRate(of: samples, start: start, count: frameSize)
            }
        }

        let activeRMS = frameRMS.filter { $0 >= localFloor * 2.5 }.sorted()
        guard !activeRMS.isEmpty else { return }
        let spanSpeechRMS = activeRMS[min(activeRMS.count - 1, Int(Double(activeRMS.count) * 0.70))]
        guard spanSpeechRMS > localFloor * 3.0 else { return }

        let breathGain: Float = 0.32 // -10 dB smooth ducking
        let minBreathFrames = 6      // 60ms contiguous breath minimum
        let boundaryFrames = min(frameCount / 2, Int(0.45 / 0.01)) // first/last 450ms
        let minSpeechFramesNeeded = 8 // guard against touching main speech body

        func isBreathFrame(_ idx: Int) -> Bool {
            let r = frameRMS[idx]
            let z = frameZCR[idx]
            return r >= localFloor * 1.4 && r < 0.22 * spanSpeechRMS && z >= 0.075 && z < 0.20
        }

        var gainPerFrame = [Float](repeating: 1.0, count: frameCount)

        // Leading 450ms
        var i = 0
        while i < boundaryFrames {
            if isBreathFrame(i) {
                var j = i
                while j < min(frameCount, boundaryFrames + minSpeechFramesNeeded) && isBreathFrame(j) {
                    j += 1
                }
                if j - i >= minBreathFrames && j <= boundaryFrames + 2 {
                    for k in i..<j { gainPerFrame[k] = breathGain }
                }
                i = j
            } else {
                i += 1
            }
        }

        // Trailing 450ms
        let trailLo = max(boundaryFrames, frameCount - boundaryFrames)
        var t = trailLo
        while t < frameCount {
            if isBreathFrame(t) {
                var j = t
                while j < frameCount && isBreathFrame(j) {
                    j += 1
                }
                if j - t >= minBreathFrames {
                    for k in t..<j { gainPerFrame[k] = breathGain }
                }
                t = j
            } else {
                t += 1
            }
        }

        // Check if any frame was ducked before computing smooth cosine envelope
        guard gainPerFrame.contains(where: { $0 < 0.99 }) else { return }

        // Smooth frame gains across a 30ms (3-frame) moving window to guarantee click-free transitions
        let radius = 3
        var smoothed = [Float](repeating: 1.0, count: frameCount)
        for idx in 0..<frameCount {
            let lo = max(0, idx - radius)
            let hi = min(frameCount - 1, idx + radius)
            var sum: Float = 0
            for k in lo...hi { sum += gainPerFrame[k] }
            smoothed[idx] = sum / Float(hi - lo + 1)
        }

        // Apply piecewise-linear sample gain interpolation
        for idx in 0..<frameCount {
            let g0 = smoothed[idx]
            let g1 = (idx + 1 < frameCount) ? smoothed[idx + 1] : g0
            let start = idx * frameSize
            if abs(g0 - 1.0) < 1e-4 && abs(g1 - 1.0) < 1e-4 { continue }
            let inv = 1.0 / Float(max(1, frameSize))
            for k in 0..<frameSize {
                samples[start + k] *= g0 + (g1 - g0) * Float(k) * inv
            }
        }
        let tailStart = frameCount * frameSize
        if tailStart < samples.count {
            let gEnd = smoothed[frameCount - 1]
            for k in tailStart..<samples.count {
                samples[k] *= gEnd
            }
        }
    }

    /// Extracts a take (single-span or multi-span clause-spliced) from full session samples,
    /// applies trim boundaries, protects trailing high-ZCR sibilants (/s/) when removing muted words,
    /// smoothly softens attached boundary breaths, and collapses overly long internal silent pauses.
    public static func extractCleanTakeSamples(
        take: Take,
        sessionSamples: [Float],
        sampleRate: Double,
        crossfadeMs: Int = 15
    ) -> [Float] {
        guard !sessionSamples.isEmpty, sampleRate > 0 else { return [] }
        let activeSpans = take.effectiveSpans
        guard !activeSpans.isEmpty else { return [] }

        let spliceFadeSamples = max(16, Int(sampleRate * min(22.0, max(12.0, Double(crossfadeMs))) / 1000.0))

        // Once spans are materialized the editor shows every cut, so export must not make further hidden ones.
        // A word muted afterwards in the sentence view still has to be cut out here.
        let isExact = take.isManuallyEdited || (take.aiOriginalSpans != nil && !take.words.contains(where: \.isMuted))

        var spanOutputs: [[Float]] = []
        spanOutputs.reserveCapacity(activeSpans.count)
        let total = sessionSamples.count
        for span in activeSpans {
            if isExact {
                // Strictly WYSIWYG: render the highlighted span without automatic word muting or gap pruning.
                let sIdx = max(0, min(total, Int(span.startTime * sampleRate)))
                let eIdx = max(sIdx, min(total, Int(span.endTime * sampleRate)))
                var slice = Array(sessionSamples[sIdx..<eIdx])
                fadeClipEdges(&slice, sampleRate: sampleRate)
                spanOutputs.append(slice)
            } else {
                let chunk = extractCleanSpanSamples(
                    spanStart: span.startTime,
                    spanEnd: span.endTime,
                    words: take.words,
                    sessionSamples: sessionSamples,
                    sampleRate: sampleRate,
                    fadeSamples: spliceFadeSamples
                )
                spanOutputs.append(chunk)
            }
        }

        if activeSpans.count == 1 {
            return spanOutputs[0]
        }

        var combined: [Float] = []
        for (i, chunk) in spanOutputs.enumerated() {
            guard !chunk.isEmpty else { continue }
            combined.append(contentsOf: chunk) // edges are already faded
            if i < activeSpans.count - 1 {
                combined.append(contentsOf: silence(ms: activeSpans[i].pauseAfterMs, sampleRate: sampleRate))
            }
        }
        return combined
    }

    /// Sample ranges of a span worth keeping after cutting muted words, stumbles between consecutive script words,
    /// and overly long internal silences.
    static func cleanSpanRanges(
        spanStart: Double,
        spanEnd: Double,
        words: [WordToken],
        sessionSamples: [Float],
        sampleRate: Double
    ) -> [Range<Int>] {
        let total = sessionSamples.count
        let startIdx = max(0, min(total, Int(spanStart * sampleRate)))
        let endIdx = max(startIdx, min(total, Int(spanEnd * sampleRate)))
        guard endIdx > startIdx else { return [] }

        let valleyWindow = max(64, Int(sampleRate * 0.01))
        let maxSnap = Int(sampleRate * 0.045)
        let sibilantZCR: Float = 0.14
        let strongSibilantZCR: Float = 0.16

        // Estimate local noise floor for ZCR/RMS-safe cutting and internal pause collapse
        let spanSlice = Array(sessionSamples[startIdx..<endIdx])
        let localFloor = max(0.0015, min(0.015, estimateNoiseFloorRMS(samples: spanSlice, frameSize: max(128, Int(sampleRate * 0.02)))))

        func frameMetrics(_ p: Int) -> (rms: Float, peak: Float, zcr: Float) {
            let safeP = max(startIdx, min(endIdx - valleyWindow, p))
            var r: Float = 0
            var pk: Float = 0
            sessionSamples.withUnsafeBufferPointer { buf in
                vDSP_rmsqv(buf.baseAddress! + safeP, 1, &r, vDSP_Length(valleyWindow))
                vDSP_maxmgv(buf.baseAddress! + safeP, 1, &pk, vDSP_Length(valleyWindow))
            }
            let z = zeroCrossingRate(of: sessionSamples, start: safeP, count: valleyWindow)
            return (r, pk, z)
        }

        // Snap a cut edge to a quiet low-RMS & low-ZCR valley (avoids slicing into /s/ fricatives)
        func snapToQuietLowZCRValley(_ sampleIdx: Int, searchLo: Int, searchHi: Int) -> Int {
            let lo = max(startIdx, min(endIdx - valleyWindow, searchLo))
            let hi = max(lo, min(endIdx - valleyWindow, searchHi))
            guard hi > lo else { return max(startIdx, min(endIdx, sampleIdx)) }
            var bestIdx = max(lo, min(hi, sampleIdx))
            var bestCost = Float.greatestFiniteMagnitude
            let step = max(32, valleyWindow / 2)
            var p = lo
            while p <= hi {
                let m = frameMetrics(p)
                let zcrPenalty: Float = (m.zcr >= sibilantZCR) ? (m.zcr * 0.08) : 0.0
                let cost = m.rms + zcrPenalty
                if cost < bestCost {
                    bestCost = cost
                    bestIdx = p + valleyWindow / 2
                }
                p += step
            }
            return bestIdx
        }

        // For the END of a muted word, advance forward past any trailing high-ZCR /s/ burst
        // so we never orphan an isolated sibilant that sounds like a doubled "-s".
        func snapMutedEndPastSibilant(_ rawEnd: Int, hardLimit: Int) -> Int {
            let startSearch = max(startIdx, min(endIdx - valleyWindow, rawEnd))
            let hi = max(startSearch, min(endIdx - valleyWindow, hardLimit))
            guard hi > startSearch else { return max(startIdx, min(endIdx, rawEnd)) }
            let step = max(32, valleyWindow / 2)
            var p = startSearch
            var seenSibilant = false
            while p <= hi {
                let m = frameMetrics(p)
                if m.zcr >= strongSibilantZCR && m.rms >= localFloor * 1.1 {
                    seenSibilant = true
                    p += step
                    continue
                }
                if seenSibilant && m.zcr < sibilantZCR && m.rms <= localFloor * 2.5 {
                    return p + valleyWindow / 2
                }
                p += step
            }
            return snapToQuietLowZCRValley(rawEnd, searchLo: max(startIdx, rawEnd - maxSnap), searchHi: rawEnd + maxSnap / 2)
        }

        var mutedIntervals: [(Int, Int)] = words
            .filter(\.isMuted)
            .compactMap { word in
                guard word.endTime > spanStart && word.startTime < spanEnd else { return nil }
                let rawStart = max(startIdx, min(endIdx, Int(word.startTime * sampleRate)))
                let rawEnd = max(rawStart, min(endIdx, Int(word.endTime * sampleRate)))
                guard rawEnd > rawStart else { return nil }
                let snappedStart = snapToQuietLowZCRValley(
                    rawStart,
                    searchLo: rawStart - maxSnap / 2,
                    searchHi: min(rawEnd, rawStart + maxSnap)
                )
                let sibLimit = min(endIdx, rawEnd + Int(sampleRate * 0.14))
                let rawEndMetrics = frameMetrics(max(startIdx, min(endIdx - valleyWindow, rawEnd)))
                let snappedEnd: Int
                if rawEndMetrics.zcr >= strongSibilantZCR && rawEndMetrics.rms >= localFloor * 1.1 {
                    snappedEnd = max(snappedStart, snapMutedEndPastSibilant(rawEnd, hardLimit: sibLimit))
                } else {
                    snappedEnd = snapToQuietLowZCRValley(
                        rawEnd,
                        searchLo: max(snappedStart, rawEnd - maxSnap),
                        searchHi: rawEnd + maxSnap / 2
                    )
                }
                return snappedEnd > snappedStart ? (snappedStart, snappedEnd) : nil
            }

        // Script-indexed inter-word gap pruning:
        // When consecutive unmuted words map to adjacent reference indices (rNext == rPrev + 1),
        // ZERO script words belong in between! However, CTC word timestamps on held CJK single chars
        // (条/根/支/只/张/朵/枝/束/盆/个/花/书/鱼) often mark only the 150ms onset while the vowel lasts 500ms+.
        // Therefore, require a verified >= 70ms quiet silence valley on BOTH sides before cutting anything!
        let unmutedSorted = words.filter { !$0.isMuted && $0.endTime > spanStart && $0.startTime < spanEnd }
            .sorted { $0.startTime < $1.startTime }
        if unmutedSorted.count >= 2 {
            let minGapCheckSec = 0.65
            let w10 = max(64, Int(sampleRate * 0.01))
            let quietThresh = localFloor * 2.2
            let reqQuietFrames = 7 // 70ms real silence required on BOTH sides!
            let decayMargin = Int(sampleRate * 0.03)
            for i in 1..<unmutedSorted.count {
                let prevW = unmutedSorted[i - 1]
                let nextW = unmutedSorted[i]
                guard let rPrev = prevW.matchedRefIndex,
                      let rNext = nextW.matchedRefIndex,
                      rNext == rPrev + 1 else { continue }
                guard nextW.startTime - prevW.endTime >= minGapCheckSec else { continue }

                let searchStart = max(startIdx, min(endIdx, Int(prevW.endTime * sampleRate)))
                let searchEnd = max(searchStart, min(endIdx, Int(nextW.startTime * sampleRate)))
                guard searchEnd - searchStart >= Int(sampleRate * 0.25) else { continue }

                // Walk forward to find true end of previous syllable (start of 70ms silence)
                var q = searchStart
                var qRun = 0
                var truePrevEnd: Int?
                while q + w10 <= searchEnd {
                    let m = frameMetrics(q)
                    if m.rms <= quietThresh && m.zcr < 0.18 {
                        qRun += 1
                        if qRun >= reqQuietFrames {
                            truePrevEnd = min(searchEnd, (q - (reqQuietFrames - 1) * w10) + decayMargin)
                            break
                        }
                    } else {
                        qRun = 0
                    }
                    q += w10
                }
                guard let gapStart = truePrevEnd else { continue }

                // Walk backward from next word onset to find true start of next syllable (end of 70ms silence)
                var b = searchEnd - w10
                var bRun = 0
                var trueNextStart: Int?
                while b >= gapStart {
                    let m = frameMetrics(b)
                    if m.rms <= quietThresh && m.zcr < 0.18 {
                        bRun += 1
                        if bRun >= reqQuietFrames {
                            trueNextStart = max(gapStart, (b + reqQuietFrames * w10) - decayMargin)
                            break
                        }
                    } else {
                        bRun = 0
                    }
                    b -= w10
                }
                guard let gapEnd = trueNextStart, gapEnd - gapStart >= Int(sampleRate * 0.14) else { continue }

                var gapMaxRMS: Float = 0
                var pScan = gapStart
                while pScan + w10 <= gapEnd {
                    var r: Float = 0
                    sessionSamples.withUnsafeBufferPointer { buf in
                        vDSP_rmsqv(buf.baseAddress! + pScan, 1, &r, vDSP_Length(w10))
                    }
                    if r > gapMaxRMS { gapMaxRMS = r }
                    pScan += w10
                }
                let hasStumbleBurst = gapMaxRMS >= localFloor * 3.5
                let isLongGap = Double(gapEnd - gapStart) / sampleRate >= 0.55
                if hasStumbleBurst || isLongGap {
                    let sStart = snapToQuietLowZCRValley(gapStart, searchLo: max(startIdx, gapStart - maxSnap / 2), searchHi: min(gapEnd, gapStart + maxSnap))
                    let sibLimit = min(endIdx, gapEnd + Int(sampleRate * 0.12))
                    let rawEndM = frameMetrics(max(startIdx, min(endIdx - valleyWindow, gapEnd)))
                    let sEnd: Int
                    if rawEndM.zcr >= strongSibilantZCR && rawEndM.rms >= localFloor * 1.1 {
                        sEnd = max(sStart, snapMutedEndPastSibilant(gapEnd, hardLimit: sibLimit))
                    } else {
                        sEnd = snapToQuietLowZCRValley(gapEnd, searchLo: max(sStart, gapEnd - maxSnap), searchHi: min(endIdx, gapEnd + maxSnap / 2))
                    }
                    if sEnd > sStart {
                        mutedIntervals.append((sStart, sEnd))
                    }
                }
            }
        }

        // Collapse overly long verified internal silent pauses (>= 0.50s -> ~0.20s)
        // strictly requiring low RMS, low peak, AND low ZCR so quiet /s/ endings are never clipped.
        let win20 = max(128, Int(sampleRate * 0.02))
        let silenceRMSThresh = max(0.0045, localFloor * 2.2)
        let silencePeakThresh = max(0.022, localFloor * 6.0)
        let minPauseFrames = Int((0.50 / 0.02).rounded()) // 500ms
        let keepTailFrames = Int((0.09 / 0.02).rounded()) // 90ms tail
        let keepLeadFrames = Int((0.11 / 0.02).rounded()) // 70ms lead + 40ms margin

        var p = startIdx
        var quietRunStart: Int? = nil
        var quietRunFrames = 0
        while p + win20 <= endIdx {
            var r: Float = 0
            var pk: Float = 0
            sessionSamples.withUnsafeBufferPointer { buf in
                vDSP_rmsqv(buf.baseAddress! + p, 1, &r, vDSP_Length(win20))
                vDSP_maxmgv(buf.baseAddress! + p, 1, &pk, vDSP_Length(win20))
            }
            let z = zeroCrossingRate(of: sessionSamples, start: p, count: win20)
            let isSilent = (r <= silenceRMSThresh && pk <= silencePeakThresh && z < sibilantZCR)
            if isSilent {
                if quietRunStart == nil { quietRunStart = p }
                quietRunFrames += 1
            } else {
                if let qStart = quietRunStart, quietRunFrames >= minPauseFrames {
                    let cutS = qStart + keepTailFrames * win20
                    let cutE = p - keepLeadFrames * win20
                    if cutE > cutS {
                        mutedIntervals.append((cutS, cutE))
                    }
                }
                quietRunStart = nil
                quietRunFrames = 0
            }
            p += win20
        }
        if let qStart = quietRunStart, quietRunFrames >= minPauseFrames {
            let cutS = qStart + keepTailFrames * win20
            let cutE = endIdx - min(keepLeadFrames * win20, win20)
            if cutE > cutS {
                mutedIntervals.append((cutS, cutE))
            }
        }

        mutedIntervals.sort { $0.0 < $1.0 }

        // Merge overlapping muted intervals
        var mergedMuted: [(Int, Int)] = []
        for interval in mutedIntervals {
            if let last = mergedMuted.last, interval.0 <= last.1 {
                mergedMuted[mergedMuted.count - 1].1 = max(last.1, interval.1)
            } else {
                mergedMuted.append(interval)
            }
        }

        var kept: [Range<Int>] = []
        var cursor = startIdx
        for (ms, me) in mergedMuted {
            if ms > cursor { kept.append(cursor..<ms) }
            cursor = max(cursor, me)
        }
        if cursor < endIdx { kept.append(cursor..<endIdx) }
        return kept
    }

    private static func extractCleanSpanSamples(
        spanStart: Double,
        spanEnd: Double,
        words: [WordToken],
        sessionSamples: [Float],
        sampleRate: Double,
        fadeSamples: Int
    ) -> [Float] {
        let total = sessionSamples.count
        let startIdx = max(0, min(total, Int(spanStart * sampleRate)))
        let endIdx = max(startIdx, min(total, Int(spanEnd * sampleRate)))
        guard endIdx > startIdx else { return [] }
        let localFloor = max(0.0015, min(0.015, estimateNoiseFloorRMS(
            samples: Array(sessionSamples[startIdx..<endIdx]),
            frameSize: max(128, Int(sampleRate * 0.02))
        )))

        // Equal-power crossfade across removed gaps (22ms)
        let keptChunks = cleanSpanRanges(
            spanStart: spanStart,
            spanEnd: spanEnd,
            words: words,
            sessionSamples: sessionSamples,
            sampleRate: sampleRate
        ).map { Array(sessionSamples[$0]) }

        guard let first = keptChunks.first else { return [] }
        var stitched = first
        let xfade = max(fadeSamples, Int(sampleRate * 0.022))
        for chunk in keptChunks.dropFirst() {
            let overlap = min(xfade, min(stitched.count, chunk.count) / 2)
            if overlap > 0 {
                let tailStart = stitched.count - overlap
                let denom = Float(max(1, overlap - 1))
                for i in 0..<overlap {
                    let phase = (Float(i) / denom) * (.pi * 0.5)
                    let outGain = cos(phase)
                    let inGain = sin(phase)
                    stitched[tailStart + i] = stitched[tailStart + i] * outGain + chunk[i] * inGain
                }
                if overlap < chunk.count {
                    stitched.append(contentsOf: chunk[overlap...])
                }
            } else {
                stitched.append(contentsOf: chunk)
            }
        }
        attenuateBoundaryBreaths(&stitched, sampleRate: sampleRate, localFloor: localFloor)
        applyAsymmetricEdgeFades(
            &stitched,
            fadeInSamples: min(fadeSamples, Int(sampleRate * 0.012)),
            fadeOutSamples: min(max(fadeSamples, Int(sampleRate * 0.022)), Int(sampleRate * 0.028))
        )
        return stitched
    }

    /// Joins segments (whose edges are already faded) back to back, with silence for each requested pause.
    public static func spliceSegments(
        segments: [(samples: [Float], pauseAfterSamples: Int)]
    ) -> (audio: [Float], ranges: [(start: Int, end: Int)]) {
        var output: [Float] = []
        var ranges: [(start: Int, end: Int)] = []
        for (i, seg) in segments.enumerated() {
            let start = output.count
            output.append(contentsOf: seg.samples)
            ranges.append((start, output.count))
            if i < segments.count - 1 {
                output.append(contentsOf: repeatElement(0, count: max(0, seg.pauseAfterSamples)))
            }
        }
        return (output, ranges)
    }

    /// Measures integrated loudness in LUFS using ITU-R BS.1770 K-weighting and absolute/relative gating.
    public static func measureIntegratedLUFS(samples: [Float], sampleRate: Double) -> Double {
        guard samples.count > Int(sampleRate * 0.1), sampleRate > 0 else { return -70.0 }

        // K-weighting stage 1: high-shelf pre-filter (+4 dB around 1.5 kHz)
        let k1 = kWeightingPreFilterCoeffs(sampleRate: sampleRate)
        // K-weighting stage 2: RLB high-pass filter (~38 Hz)
        let k2 = kWeightingRLBCoeffs(sampleRate: sampleRate)

        let filtered = applyBiquad(samples: applyBiquad(samples: samples, coeffs: k1), coeffs: k2)

        let blockSize = max(1, Int(sampleRate * 0.4)) // 400ms block
        let hopSize = max(1, Int(sampleRate * 0.1))   // 75% overlap (100ms hop)

        var blockEnergies: [Double] = []
        if filtered.count < blockSize {
            var ms: Float = 0
            vDSP_measqv(filtered, 1, &ms, vDSP_Length(filtered.count))
            blockEnergies.append(Double(ms))
        } else {
            var pos = 0
            while pos + blockSize <= filtered.count {
                var ms: Float = 0
                filtered.withUnsafeBufferPointer { buf in
                    vDSP_measqv(buf.baseAddress! + pos, 1, &ms, vDSP_Length(blockSize))
                }
                blockEnergies.append(Double(ms))
                pos += hopSize
            }
        }

        // Absolute gate: -70 LKFS
        let absGate = pow(10.0, (-70.0 + 0.691) / 10.0)
        let absGated = blockEnergies.filter { $0 > absGate }
        guard !absGated.isEmpty else { return -70.0 }

        let absMean = absGated.reduce(0, +) / Double(absGated.count)
        let relThresholdLUFS = -0.691 + 10.0 * log10(absMean) - 10.0
        let relGate = pow(10.0, (relThresholdLUFS + 0.691) / 10.0)

        let relGated = absGated.filter { $0 > relGate }
        let finalMean = relGated.isEmpty ? absMean : (relGated.reduce(0, +) / Double(relGated.count))
        return -0.691 + 10.0 * log10(max(1e-12, finalMean))
    }

    /// Smooth envelope-based gentle vocal compressor preserving natural dynamics without waveshaping distortion.
    public static func applyGentleVocalCompressor(
        samples: [Float],
        sampleRate: Double,
        thresholdDB: Double = -18.0,
        ratio: Double = 2.2,
        attackMs: Double = 12.0,
        releaseMs: Double = 120.0
    ) -> [Float] {
        guard !samples.isEmpty, sampleRate > 0 else { return samples }
        let attackCoeff = Float(exp(-1.0 / max(1.0, sampleRate * attackMs / 1000.0)))
        let releaseCoeff = Float(exp(-1.0 / max(1.0, sampleRate * releaseMs / 1000.0)))
        let thresholdLin = Float(pow(10.0, thresholdDB / 20.0))
        let invSlope = Float(1.0 - 1.0 / max(1.0, ratio))

        var out = [Float](repeating: 0, count: samples.count)
        var env: Float = 0.0
        for i in 0..<samples.count {
            let x = samples[i]
            let ax = abs(x)
            if ax > env {
                env = attackCoeff * env + (1.0 - attackCoeff) * ax
            } else {
                env = releaseCoeff * env + (1.0 - releaseCoeff) * ax
            }
            let gain: Float
            if env > thresholdLin {
                let overDB = 20.0 * log10(env / thresholdLin)
                let reduceDB = overDB * invSlope
                gain = pow(10.0, -reduceDB / 20.0)
            } else {
                gain = 1.0
            }
            out[i] = x * gain
        }
        return out
    }

    /// Normalizes audio to target LUFS (default -14.0 for YouTube) using gentle vocal compression
    /// + smooth fast-attack/slow-release envelope peak limiting at -1.0 dBTP (zero brick-wall flat tops).
    public static func normalizeLoudness(
        samples: [Float],
        sampleRate: Double,
        targetLUFS: Double = -14.0,
        truePeakLimitDB: Double = -1.0
    ) -> [Float] {
        guard !samples.isEmpty else { return samples }

        // 1. Gently tame transient spikes relative to voice body while keeping healthy dynamics
        var work = applyGentleVocalCompressor(samples: samples, sampleRate: sampleRate)
        let currentLUFS = measureIntegratedLUFS(samples: work, sampleRate: sampleRate)
        guard currentLUFS > -65.0 else { return samples }

        let gainDB = max(-18.0, min(20.0, targetLUFS - currentLUFS))
        let gainLinear = Float(pow(10.0, gainDB / 20.0))
        var g = gainLinear
        vDSP_vsmul(work, 1, &g, &work, 1, vDSP_Length(work.count))

        // 2. Smooth envelope peak limiter (2ms attack, 70ms release, ceiling -1.0 dBTP)
        let peakCeiling = Float(pow(10.0, truePeakLimitDB / 20.0))
        work = applySmoothPeakLimiter(samples: work, sampleRate: sampleRate, ceiling: peakCeiling, attackMs: 2.0, releaseMs: 70.0)

        // 3. One gentle makeup pass if limiting shaved >0.3 LUFS
        let afterLUFS = measureIntegratedLUFS(samples: work, sampleRate: sampleRate)
        let residualDB = targetLUFS - afterLUFS
        if abs(residualDB) > 0.3 && afterLUFS > -65.0 {
            let makeupDB = max(-3.0, min(3.0, residualDB))
            var m = Float(pow(10.0, makeupDB / 20.0))
            vDSP_vsmul(work, 1, &m, &work, 1, vDSP_Length(work.count))
            work = applySmoothPeakLimiter(samples: work, sampleRate: sampleRate, ceiling: peakCeiling, attackMs: 1.5, releaseMs: 65.0)
        }
        return work
    }

    private static func applySmoothPeakLimiter(
        samples: [Float],
        sampleRate: Double,
        ceiling: Float,
        attackMs: Double,
        releaseMs: Double
    ) -> [Float] {
        let attackCoeff = Float(exp(-1.0 / max(1.0, sampleRate * attackMs / 1000.0)))
        let releaseCoeff = Float(exp(-1.0 / max(1.0, sampleRate * releaseMs / 1000.0)))
        var out = samples
        var gain: Float = 1.0

        for i in 0..<samples.count {
            let ax = abs(samples[i])
            let needed: Float = ax > ceiling ? (ceiling / max(1e-6, ax)) : 1.0
            if needed < gain {
                gain = attackCoeff * gain + (1.0 - attackCoeff) * needed
            } else {
                gain = releaseCoeff * gain + (1.0 - releaseCoeff) * needed
            }
            let limited = samples[i] * gain
            // Safety clamp only if an instantaneous 1-sample spike slips through attack
            out[i] = max(-ceiling, min(ceiling, limited))
        }
        return out
    }

    // MARK: - Biquad Helpers

    private static func applyBiquad(samples: [Float], coeffs: [Double]) -> [Float] {
        var out = [Float](repeating: 0, count: samples.count)
        let b0 = coeffs[0], b1 = coeffs[1], b2 = coeffs[2]
        let a1 = coeffs[3], a2 = coeffs[4]
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0..<samples.count {
            let x0 = Double(samples[i])
            let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1
            x1 = x0
            y2 = y1
            y1 = y0
            out[i] = Float(y0)
        }
        return out
    }

    /// ITU-R BS.1770-4 Stage 1 high-shelf pre-filter calculated dynamically for any sample rate.
    private static func kWeightingPreFilterCoeffs(sampleRate: Double) -> [Double] {
        let f0 = 1681.974450955533
        let gDB = 3.999843853973347
        let q = 0.7071752369554196
        let k = tan(Double.pi * f0 / sampleRate)
        let vh = pow(10.0, gDB / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let a0 = 1.0 + k / q + k * k
        let b0 = (vh + vb * k / q + k * k) / a0
        let b1 = 2.0 * (k * k - vh) / a0
        let b2 = (vh - vb * k / q + k * k) / a0
        let a1 = 2.0 * (k * k - 1.0) / a0
        let a2 = (1.0 - k / q + k * k) / a0
        return [b0, b1, b2, a1, a2]
    }

    /// ITU-R BS.1770-4 Stage 2 RLB high-pass filter calculated dynamically for any sample rate.
    private static func kWeightingRLBCoeffs(sampleRate: Double) -> [Double] {
        let f0 = 38.13547087602444
        let q = 0.5003270373238773
        let k = tan(Double.pi * f0 / sampleRate)
        let a0 = 1.0 + k / q + k * k
        let b0 = 1.0 / a0
        let b1 = -2.0 / a0
        let b2 = 1.0 / a0
        let a1 = 2.0 * (k * k - 1.0) / a0
        let a2 = (1.0 - k / q + k * k) / a0
        return [b0, b1, b2, a1, a2]
    }
}
