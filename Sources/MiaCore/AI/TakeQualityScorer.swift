import Foundation

public enum TakeQualityScorer {
    /// Scores all takes across the project using real audio SNR, clipping ratio,
    /// script alignment / Whisper confidence, and pacing consistency.
    /// Marks the highest-scoring take with `isAIRecommended = true` whenever a line has >= 2 takes.
    public static func scoreProject(
        _ project: inout Project,
        sessionURLProvider: (RecordingSession) -> URL
    ) {
        let sessionMap = Dictionary(uniqueKeysWithValues: project.sessions.map { ($0.id, $0) })
        var audioCache: [UUID: AudioBufferData] = [:]

        // First compute raw speaking rates across all takes to find median project pace
        var rates: [Double] = []
        for line in project.allLines {
            for take in line.takes where take.duration > 0.25 {
                let tokenCount = Double(max(1, BilingualText.tokenize(take.effectiveTranscript).count))
                rates.append(tokenCount / take.duration)
            }
        }
        rates.sort()
        let medianRate = rates.isEmpty ? 3.5 : rates[rates.count / 2]

        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                var line = project.chapters[ci].lines[li]
                guard !line.takes.isEmpty else { continue }

                let refTokens = BilingualText.tokenize(line.spokenText)

                for ti in line.takes.indices {
                    var take = line.takes[ti]
                    take.isAIRecommended = false

                    let details: TakeQualityDetails
                    if let session = sessionMap[take.sessionId] {
                        let buffer: AudioBufferData?
                        if let cached = audioCache[session.id] {
                            buffer = cached
                        } else if let loaded = try? AudioDSP.readMonoFloatSamples(from: sessionURLProvider(session)) {
                            audioCache[session.id] = loaded
                            buffer = loaded
                        } else {
                            buffer = nil
                        }

                        if let buffer {
                            let sIdx = max(0, min(buffer.samples.count, Int(take.trimStart * buffer.sampleRate)))
                            let eIdx = max(sIdx, min(buffer.samples.count, Int(take.trimEnd * buffer.sampleRate)))
                            let slice = eIdx > sIdx ? Array(buffer.samples[sIdx..<eIdx]) : []
                            details = computeDetails(
                                samples: slice,
                                sampleRate: buffer.sampleRate,
                                take: take,
                                referenceTokens: refTokens,
                                medianRate: medianRate
                            )
                        } else {
                            details = computeTextOnlyDetails(take: take, referenceTokens: refTokens, medianRate: medianRate)
                        }
                    } else {
                        details = computeTextOnlyDetails(take: take, referenceTokens: refTokens, medianRate: medianRate)
                    }

                    take.qualityDetails = details
                    take.qualityScore = combineScore(details)
                    line.takes[ti] = take
                }

                // Mark top-scoring take as AI recommended when there are multiple takes
                if line.takes.count >= 2,
                   let bestIdx = line.takes.indices.max(by: {
                       (line.takes[$0].qualityScore ?? 0) < (line.takes[$1].qualityScore ?? 0)
                   }) {
                    line.takes[bestIdx].isAIRecommended = true
                }

                project.chapters[ci].lines[li] = line
            }
        }
    }

    public static func computeDetails(
        samples: [Float],
        sampleRate: Double,
        take: Take,
        referenceTokens: [String],
        medianRate: Double
    ) -> TakeQualityDetails {
        let snrDB: Double
        let clippingRatio: Double
        if !samples.isEmpty {
            let speechRMS = Double(max(1e-6, AudioDSP.rms(of: samples)))
            let frameSize = max(128, Int(sampleRate * 0.02))
            let noiseRMS = Double(max(1e-6, AudioDSP.estimateNoiseFloorRMS(samples: samples, frameSize: frameSize)))
            snrDB = max(0, min(50, 20.0 * log10(speechRMS / noiseRMS)))
            clippingRatio = AudioDSP.clippingRatio(of: samples, threshold: 0.98)
        } else {
            snrDB = 20
            clippingRatio = 0
        }

        let textMetrics = computeTextOnlyDetails(take: take, referenceTokens: referenceTokens, medianRate: medianRate)
        return TakeQualityDetails(
            snrDB: snrDB,
            clippingRatio: clippingRatio,
            alignmentConfidence: textMetrics.alignmentConfidence,
            pacingScore: textMetrics.pacingScore
        )
    }

    public static func combineScore(_ d: TakeQualityDetails) -> Double {
        // SNR: 5dB -> 0, 30dB+ -> 100
        let snrNorm = max(0.0, min(1.0, (d.snrDB - 5.0) / 25.0))
        // Clipping penalty: even 0.2% clipped heavily penalizes score
        let clipPenalty = min(0.55, d.clippingRatio * 120.0)
        // Weighted total [0...100]
        let raw = (0.30 * snrNorm + 0.50 * d.alignmentConfidence + 0.20 * d.pacingScore - clipPenalty)
        return max(0.0, min(100.0, raw * 100.0))
    }

    private static func computeTextOnlyDetails(
        take: Take,
        referenceTokens: [String],
        medianRate: Double
    ) -> TakeQualityDetails {
        let uttTokens = BilingualText.tokenize(take.effectiveTranscript)
        let whisperConf: Double
        if take.words.isEmpty {
            whisperConf = 0.8
        } else {
            whisperConf = take.words.map(\.confidence).reduce(0, +) / Double(take.words.count)
        }

        let alignConf: Double
        if !referenceTokens.isEmpty && !uttTokens.isEmpty {
            let sim = ScriptAligner.similarityScore(utterance: uttTokens, reference: referenceTokens)
            alignConf = 0.70 * sim + 0.30 * whisperConf
        } else {
            alignConf = whisperConf
        }

        let pacing: Double
        if take.duration > 0.2 && medianRate > 0.1 {
            let rate = Double(max(1, uttTokens.count)) / take.duration
            let ratio = rate / medianRate
            let dev = abs(log(max(0.1, ratio)))
            pacing = max(0.2, min(1.0, 1.0 - dev * 0.7))
        } else {
            pacing = 0.75
        }

        return TakeQualityDetails(
            snrDB: 22.0,
            clippingRatio: 0,
            alignmentConfidence: max(0, min(1, alignConf)),
            pacingScore: pacing
        )
    }
}
