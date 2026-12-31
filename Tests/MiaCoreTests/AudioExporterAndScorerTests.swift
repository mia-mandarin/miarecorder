import XCTest
@testable import MiaCore

final class AudioExporterAndScorerTests: XCTestCase {
    func testChapterSplitExportAndSRT() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("miarec_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sr = 48000.0
        let s1 = (0..<Int(sr * 2.0)).map { i in 0.25 * Float(sin(2.0 * .pi * 440.0 * Double(i) / sr)) }
        let srcURL = tempDir.appendingPathComponent("session.wav")
        try AudioDSP.writeMonoWAV(samples: s1, sampleRate: sr, to: srcURL)

        let session = RecordingSession(id: UUID(), audioFilename: "session.wav", sampleRate: sr, duration: 2.0)
        var ch1 = Chapter(title: "01_intro", explicitFilename: "01_intro.wav")
        let t1 = Take(sessionId: session.id, startTime: 0.0, endTime: 0.9, transcript: "大家好")
        ch1.lines = [ScriptLine(chapterId: ch1.id, text: "大家好", takes: [t1], selectedTakeId: t1.id)]

        var ch2 = Chapter(title: "02_vocab", explicitFilename: "02_vocab.wav")
        let t2 = Take(sessionId: session.id, startTime: 1.0, endTime: 2.0, transcript: "你好")
        ch2.lines = [ScriptLine(chapterId: ch2.id, text: "你好", takes: [t2], selectedTakeId: t2.id)]

        let project = Project(title: "Demo", chapters: [ch1, ch2], sessions: [session])
        let outDir = tempDir.appendingPathComponent("export")

        let result = try AudioExporter.export(
            project: project,
            request: ExportRequest(format: .wav, mode: .splitByChapter, includeSRT: true, destinationURL: outDir)
        ) { _ in srcURL }

        XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("01_intro.wav").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("01_intro.srt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("02_vocab.wav").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("02_vocab.srt").path))
        XCTAssertEqual(result.outputFiles.count, 4)

        let srt = try String(contentsOf: outDir.appendingPathComponent("01_intro.srt"), encoding: .utf8)
        XCTAssertTrue(srt.contains("大家好"))
        XCTAssertTrue(srt.contains("-->"))
    }

    func testQualityScorerPrefersCleanOverClippedTake() {
        let sr = 16000.0
        let clean = (0..<Int(sr * 1.0)).map { i in 0.25 * Float(sin(2.0 * .pi * 400.0 * Double(i) / sr)) }
        let clipped = (0..<Int(sr * 1.0)).map { i -> Float in
            let v = 1.5 * Float(sin(2.0 * .pi * 400.0 * Double(i) / sr))
            return max(-1.0, min(1.0, v))
        }
        let ref = BilingualText.tokenize("你好世界")
        let t = Take(sessionId: UUID(), startTime: 0, endTime: 1.0, transcript: "你好世界")

        let cleanDetails = TakeQualityScorer.computeDetails(samples: clean, sampleRate: sr, take: t, referenceTokens: ref, medianRate: 4.0)
        let clippedDetails = TakeQualityScorer.computeDetails(samples: clipped, sampleRate: sr, take: t, referenceTokens: ref, medianRate: 4.0)

        XCTAssertFalse(cleanDetails.hasClipping)
        XCTAssertTrue(clippedDetails.hasClipping)
        XCTAssertGreaterThan(TakeQualityScorer.combineScore(cleanDetails), TakeQualityScorer.combineScore(clippedDetails))
    }

    func testVADCentisecondsParsing() {
        let raw = """
        Detected 2 speech segments:
        Speech segment 0: start = 94.00, end = 386.00
        Speech segment 1: start = 469.00, end = 629.00
        """
        let segs = SileroVADService.parseSegments(from: raw)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].start, 0.94, accuracy: 0.001)
        XCTAssertEqual(segs[0].end, 3.86, accuracy: 0.001)
        XCTAssertEqual(segs[1].start, 4.69, accuracy: 0.001)
        XCTAssertEqual(segs[1].end, 6.29, accuracy: 0.001)
    }
}
