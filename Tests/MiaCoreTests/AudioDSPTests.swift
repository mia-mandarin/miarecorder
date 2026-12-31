import XCTest
@testable import MiaCore

final class AudioDSPTests: XCTestCase {
    private func makeSine(freq: Double, amplitude: Float, sampleRate: Double, duration: Double) -> [Float] {
        let count = Int(sampleRate * duration)
        return (0..<count).map { i in
            amplitude * Float(sin(2.0 * .pi * freq * Double(i) / sampleRate))
        }
    }

    func testHighPassAttenuatesRumble() {
        let sr = 48000.0
        let rumble = makeSine(freq: 25.0, amplitude: 0.5, sampleRate: sr, duration: 1.0)
        let voice = makeSine(freq: 500.0, amplitude: 0.5, sampleRate: sr, duration: 1.0)

        let filteredRumble = AudioDSP.applyHighPassFilter(samples: rumble, sampleRate: sr, cutoffHz: 80.0)
        let filteredVoice = AudioDSP.applyHighPassFilter(samples: voice, sampleRate: sr, cutoffHz: 80.0)

        XCTAssertLessThan(AudioDSP.rms(of: filteredRumble), AudioDSP.rms(of: rumble) * 0.25)
        XCTAssertGreaterThan(AudioDSP.rms(of: filteredVoice), AudioDSP.rms(of: voice) * 0.90)
    }

    func testLoudnessNormalizationTargetsMinus14LUFS() {
        let sr = 48000.0
        let quiet = makeSine(freq: 1000.0, amplitude: 0.05, sampleRate: sr, duration: 2.0)
        let normalized = AudioDSP.normalizeLoudness(samples: quiet, sampleRate: sr, targetLUFS: -14.0, truePeakLimitDB: -1.0)
        let measured = AudioDSP.measureIntegratedLUFS(samples: normalized, sampleRate: sr)

        XCTAssertEqual(measured, -14.0, accuracy: 0.5)
        XCTAssertLessThanOrEqual(AudioDSP.peak(of: normalized), 0.95)
    }

    func testMutedWordExtractionRemovesSegmentCleanly() {
        let sr = 16000.0
        let samples = makeSine(freq: 440.0, amplitude: 0.3, sampleRate: sr, duration: 2.0)
        let take = Take(
            sessionId: UUID(),
            startTime: 0.0,
            endTime: 2.0,
            words: [
                WordToken(text: "A", startTime: 0.0, endTime: 0.5, isMuted: false),
                WordToken(text: "BAD", startTime: 0.5, endTime: 1.1, isMuted: true),
                WordToken(text: "B", startTime: 1.1, endTime: 2.0, isMuted: false)
            ]
        )
        let extracted = AudioDSP.extractCleanTakeSamples(take: take, sessionSamples: samples, sampleRate: sr, crossfadeMs: 15)
        let outDur = Double(extracted.count) / sr
        XCTAssertEqual(outDur, 1.385, accuracy: 0.05)
        // Edge fade ensures start/end near zero (no click)
        XCTAssertLessThan(abs(extracted.first ?? 1), 0.01)
        XCTAssertLessThan(abs(extracted.last ?? 1), 0.01)
    }

    func testDenoiseAttenuatesQuietFloorWithoutCrushingSpeech() {
        let sr = 16000.0
        // Use low-ZCR room hum (120Hz) for stationary noise floor test
        let quiet = makeSine(freq: 120.0, amplitude: 0.01, sampleRate: sr, duration: 0.5)
        let loud = makeSine(freq: 600.0, amplitude: 0.35, sampleRate: sr, duration: 0.5)
        let combined = quiet + loud

        let denoised = AudioDSP.applyLightDenoise(samples: combined, sampleRate: sr)
        let quietBefore = AudioDSP.rms(of: Array(combined[2000..<6000]))
        let quietAfter = AudioDSP.rms(of: Array(denoised[2000..<6000]))
        let loudBefore = AudioDSP.rms(of: Array(combined[10000..<15000]))
        let loudAfter = AudioDSP.rms(of: Array(denoised[10000..<15000]))

        // Gentle minGain=0.45 (~7dB) attenuation with smooth release ramp
        XCTAssertLessThan(quietAfter, quietBefore * 0.72)
        XCTAssertGreaterThan(loudAfter, loudBefore * 0.90)
    }

    func testDenoisePreservesHighZCRSibilant() {
        let sr = 16000.0
        let quietHum = makeSine(freq: 100.0, amplitude: 0.008, sampleRate: sr, duration: 0.4)
        // High-ZCR quiet sibilant (/s/-like ~4.8kHz burst)
        let sibilant = makeSine(freq: 4800.0, amplitude: 0.015, sampleRate: sr, duration: 0.2)
        let speech = makeSine(freq: 440.0, amplitude: 0.30, sampleRate: sr, duration: 0.4)
        let combined = quietHum + speech + sibilant + quietHum

        let denoised = AudioDSP.applyLightDenoise(samples: combined, sampleRate: sr, noiseFloorRMS: 0.006)
        let sibStart = Int(0.82 * sr)
        let sibEnd = Int(0.98 * sr)
        let sibBefore = AudioDSP.rms(of: Array(combined[sibStart..<sibEnd]))
        let sibAfter = AudioDSP.rms(of: Array(denoised[sibStart..<sibEnd]))
        XCTAssertGreaterThan(sibAfter, sibBefore * 0.92)
    }

    func testLongPauseCollapseAndScriptIndexedGapPruning() {
        let sr = 16000.0
        var samples = [Float](repeating: 0, count: Int(sr * 3.0))
        // Word 1: 0.0..0.4s
        for i in 0..<Int(0.4 * sr) {
            samples[i] = 0.25 * Float(sin(2.0 * .pi * 440.0 * Double(i) / sr))
        }
        // Untagged vocal stumble burst: 0.65..0.85s between adjacent script words (r=0, r=1)
        for i in Int(0.65 * sr)..<Int(0.85 * sr) {
            samples[i] = 0.20 * Float(sin(2.0 * .pi * 300.0 * Double(i) / sr))
        }
        // Word 2: 1.1..1.5s, then 0.8s silence, then Word 3: 2.3..2.7s
        for i in Int(1.1 * sr)..<Int(1.5 * sr) {
            samples[i] = 0.25 * Float(sin(2.0 * .pi * 440.0 * Double(i) / sr))
        }
        for i in Int(2.3 * sr)..<Int(2.7 * sr) {
            samples[i] = 0.25 * Float(sin(2.0 * .pi * 440.0 * Double(i) / sr))
        }

        let take = Take(
            sessionId: UUID(),
            startTime: 0.0,
            endTime: 2.7,
            words: [
                WordToken(text: "hello", startTime: 0.0, endTime: 0.4, matchedRefIndex: 0),
                WordToken(text: "world", startTime: 1.1, endTime: 1.5, matchedRefIndex: 1),
                WordToken(text: "end", startTime: 2.3, endTime: 2.7, matchedRefIndex: 2)
            ]
        )
        let extracted = AudioDSP.extractCleanTakeSamples(take: take, sessionSamples: samples, sampleRate: sr, crossfadeMs: 10)
        let outDur = Double(extracted.count) / sr
        // Original 2.7s should collapse BOTH the untagged inter-word stumble AND the 0.8s dead pause!
        XCTAssertLessThan(outDur, 1.95)
        XCTAssertGreaterThan(outDur, 1.25)
    }

    func testBoundaryRefinerNasalOnsetWalkBack() {
        let sr = 16000.0
        var samples = [Float](repeating: 0, count: Int(sr * 2.0))
        // Soft continuous nasal /n/ (0.40..0.60s, rms~0.08) leading into loud vowel /ow/ (0.60..1.00s, rms~0.28)
        for i in Int(0.40 * sr)..<Int(0.60 * sr) {
            samples[i] = 0.11 * Float(sin(2.0 * .pi * 250.0 * Double(i) / sr))
        }
        for i in Int(0.60 * sr)..<Int(1.00 * sr) {
            samples[i] = 0.35 * Float(sin(2.0 * .pi * 440.0 * Double(i) / sr))
        }

        let env = AcousticEnvelope.compute(samples: samples, sampleRate: sr, frameDuration: 0.01)
        let sid = UUID(), chId = UUID()
        // Intentionally late start inside the vowel (0.62s) — 220ms after /n/ began at 0.40s!
        let take = Take(sessionId: sid, startTime: 0.62, endTime: 1.00, transcript: "now")
        var project = Project(
            title: "NasalTest",
            chapters: [Chapter(id: chId, title: "01", lines: [
                ScriptLine(chapterId: chId, text: "now", takes: [take], selectedTakeId: take.id)
            ])],
            sessions: [RecordingSession(id: sid, audioFilename: "a.wav", sampleRate: sr, duration: 2.0)]
        )

        AudioBoundaryRefiner.refineSessionTakes(in: &project, sessionId: sid, envelope: env)
        let refined = project.chapters[0].lines[0].takes[0]
        XCTAssertLessThanOrEqual(refined.trimStart, 0.40)
        XCTAssertGreaterThanOrEqual(refined.trimStart, 0.32)
    }

    func testBoundaryRefinerExpandsEarlyWhisperEndWithoutBleedingIntoNextTake() {
        let sr = 16000.0
        var samples = [Float](repeating: 0, count: Int(sr * 6.0))
        // Take 1 real speech: 0.50s .. 2.30s
        for i in Int(0.50 * sr)..<Int(2.30 * sr) {
            samples[i] = 0.25 * Float(sin(2.0 * .pi * 440.0 * Double(i) / sr))
        }
        // Take 2 real speech: 2.80s .. 4.50s
        for i in Int(2.80 * sr)..<Int(4.50 * sr) {
            samples[i] = 0.25 * Float(sin(2.0 * .pi * 520.0 * Double(i) / sr))
        }

        let env = AcousticEnvelope.compute(samples: samples, sampleRate: sr, frameDuration: 0.01)
        let sid = UUID()
        let chId = UUID()
        // Intentionally early Whisper endTime on Take 1 (1.75s instead of 2.30s!)
        let t1 = Take(sessionId: sid, startTime: 0.55, endTime: 1.75, transcript: "hello")
        let t2 = Take(sessionId: sid, startTime: 2.85, endTime: 4.10, transcript: "world")
        var project = Project(
            title: "BoundaryTest",
            chapters: [Chapter(id: chId, title: "01", lines: [
                ScriptLine(chapterId: chId, text: "hello", takes: [t1], selectedTakeId: t1.id),
                ScriptLine(chapterId: chId, text: "world", takes: [t2], selectedTakeId: t2.id)
            ])],
            sessions: [RecordingSession(id: sid, audioFilename: "a.wav", sampleRate: sr, duration: 6.0)]
        )

        AudioBoundaryRefiner.refineSessionTakes(in: &project, sessionId: sid, envelope: env)
        let refined1 = project.chapters[0].lines[0].takes[0]
        let refined2 = project.chapters[0].lines[1].takes[0]

        // Take 1 expands all the way past 2.30s to capture the full ending, WITHOUT bleeding into 2.80s!
        XCTAssertGreaterThanOrEqual(refined1.trimEnd, 2.30)
        XCTAssertLessThan(refined1.trimEnd, 2.78)
        XCTAssertLessThanOrEqual(refined1.trimStart, 0.51)

        // Take 2 also expands past 4.50s and starts cleanly before 2.80s!
        XCTAssertGreaterThanOrEqual(refined2.trimEnd, 4.50)
        XCTAssertLessThanOrEqual(refined2.trimStart, 2.81)
    }

    func testAttenuateBoundaryBreathsDucksInhaleWithoutCrushingSibilants() {
        let sr = 48000.0
        var samples = [Float](repeating: 0, count: Int(sr * 1.4))
        // Leading 180ms breath-band signal (ZCR ~0.12 -> ~2880 Hz on 48kHz)
        for i in 0..<Int(sr * 0.18) {
            samples[i] = 0.03 * Float(sin(2.0 * .pi * 2880.0 * Double(i) / sr))
        }
        // Main voiced speech body (0.20 .. 1.10s)
        for i in Int(sr * 0.20)..<Int(sr * 1.10) {
            samples[i] = 0.25 * Float(sin(2.0 * .pi * 220.0 * Double(i) / sr))
        }
        // Trailing high-ZCR /s/ sibilant (1.12 .. 1.32s, ZCR ~0.30 -> ~7200 Hz)
        for i in Int(sr * 1.12)..<Int(sr * 1.32) {
            samples[i] = 0.03 * Float(sin(2.0 * .pi * 7200.0 * Double(i) / sr))
        }

        let breathBefore = AudioDSP.rms(of: Array(samples[Int(sr * 0.04)..<Int(sr * 0.14)]))
        let sibBefore = AudioDSP.rms(of: Array(samples[Int(sr * 1.16)..<Int(sr * 1.28)]))
        AudioDSP.attenuateBoundaryBreaths(&samples, sampleRate: sr, localFloor: 0.002)
        let breathAfter = AudioDSP.rms(of: Array(samples[Int(sr * 0.04)..<Int(sr * 0.14)]))
        let sibAfter = AudioDSP.rms(of: Array(samples[Int(sr * 1.16)..<Int(sr * 1.28)]))

        XCTAssertLessThan(breathAfter, breathBefore * 0.55, "Mid-ZCR quiet boundary breath should be smoothly ducked")
        XCTAssertGreaterThan(sibAfter, sibBefore * 0.90, "High-ZCR /s/ sibilant must remain strictly protected")
    }

    func testInterWordGapPrunerProtectsContinuousHeldSyllable() {
        let sr = 16000.0
        var samples = [Float](repeating: 0, count: Int(sr * 2.0))
        // Continuous held syllable from 0.20s to 1.60s with NO 70ms silence valley
        for i in Int(sr * 0.20)..<Int(sr * 1.60) {
            samples[i] = 0.22 * Float(sin(2.0 * .pi * 300.0 * Double(i) / sr))
        }
        // Adjacent matchedRefIndex words with an artificially wide 0.80s timestamp gap across the held vowel
        let w1 = WordToken(text: "条", startTime: 0.25, endTime: 0.40, confidence: 0.9, matchedRefIndex: 0)
        let w2 = WordToken(text: "next", startTime: 1.20, endTime: 1.55, confidence: 0.9, matchedRefIndex: 1)
        let take = Take(sessionId: UUID(), startTime: 0.20, endTime: 1.60, trimStart: 0.20, trimEnd: 1.60, transcript: "条 next", words: [w1, w2])

        let extracted = AudioDSP.extractCleanTakeSamples(take: take, sessionSamples: samples, sampleRate: sr)
        // Must NOT excise the continuous vowel body!
        XCTAssertEqual(Double(extracted.count) / sr, 1.40, accuracy: 0.05)
    }
}
