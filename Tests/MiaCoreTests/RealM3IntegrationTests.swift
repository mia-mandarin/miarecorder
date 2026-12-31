import XCTest
@testable import MiaCore

final class RealM3IntegrationTests: XCTestCase {
    func testEndToEndBilingualVADWhisperAlignScoreAndExport() async throws {
        guard let tools = BundledTools.locate() else {
            throw XCTSkip("Bundled whisper tools/models not present")
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miarec_e2e_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Synthesize realistic bilingual Chinese + English recording with:
        // - line 1: intro greeting
        // - long pause (1.8s)
        // - line 2 take 1: stumble/incomplete
        // - pause (1.0s)
        // - line 2 take 2: full clean retake
        // - line 3: vocab explanation (chapter 2: 02_vocab.wav)
        func synth(_ text: String, voice: String, name: String) throws -> [Float] {
            let aiff = tempDir.appendingPathComponent("\(name).aiff")
            let wav = tempDir.appendingPathComponent("\(name).wav")
            let p1 = Process()
            p1.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p1.arguments = ["-v", voice, "-o", aiff.path, text]
            try p1.run()
            p1.waitUntilExit()
            XCTAssertEqual(p1.terminationStatus, 0)

            let p2 = Process()
            p2.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
            p2.arguments = ["-f", "WAVE", "-d", "LEI16@48000", "-c", "1", aiff.path, wav.path]
            try p2.run()
            p2.waitUntilExit()
            XCTAssertEqual(p2.terminationStatus, 0)

            return try AudioDSP.readMonoFloatSamples(from: wav).samples
        }

        let sr = 48000.0
        let silenceShort = [Float](repeating: 0, count: Int(sr * 1.0))
        let silenceLong = [Float](repeating: 0, count: Int(sr * 1.8))

        let c1 = try synth("大家好，欢迎来到今天的中文课。", voice: "Tingting", name: "c1")
        let c2Bad = try synth("今天我们学习不", voice: "Tingting", name: "c2_bad")
        let c2Good = try synth("今天我们学习不好意思这个词。", voice: "Tingting", name: "c2_good")
        let c3 = try synth("Welcome to the vocabulary section.", voice: "Samantha", name: "c3")

        var full: [Float] = []
        full.append(contentsOf: silenceShort)
        full.append(contentsOf: c1)
        full.append(contentsOf: silenceLong)
        full.append(contentsOf: c2Bad)
        full.append(contentsOf: silenceShort)
        full.append(contentsOf: c2Good)
        full.append(contentsOf: silenceShort)
        full.append(contentsOf: c3)
        full.append(contentsOf: silenceShort)

        let sessionWAV = tempDir.appendingPathComponent("session48k.wav")
        try AudioDSP.writeMonoWAV(samples: full, sampleRate: sr, to: sessionWAV)

        let wav16k = tempDir.appendingPathComponent("session16k.wav")
        try AudioResampler.resampleTo16kMonoWAV(inputURL: sessionWAV, outputURL: wav16k)

        // 1. Silero VAD
        let vad = SileroVADService()
        let rawVAD = try await vad.detectSpeechSegments(wav16kURL: wav16k, tools: tools)
        let mergedVAD = SileroVADService.mergeCloseSegments(rawVAD, maxGap: 0.28)
        print("E2E VAD segments:", mergedVAD)
        XCTAssertGreaterThanOrEqual(mergedVAD.count, 3)

        // Verify VAD timestamps are in seconds (not centiseconds!)
        let totalDur = Double(full.count) / sr
        XCTAssertLessThanOrEqual(mergedVAD.last!.end, totalDur + 0.5)
        XCTAssertGreaterThan(mergedVAD.first!.start, 0.5)
        XCTAssertLessThan(mergedVAD.first!.start, 2.0)

        // 2. Whisper large-v3-turbo bilingual transcription via VAD compaction
        let script = """
        # 01_intro.wav
        大家好，欢迎来到今天的中文课。
        今天我们学习不好意思这个词。

        # 02_vocab.wav
        Welcome to the vocabulary section.
        """
        let chapters = ScriptParser.parse(rawText: script, treatBracketsAsNotes: true)
        let session = RecordingSession(id: UUID(), audioFilename: "session48k.wav", sampleRate: sr, duration: totalDur)
        var project = Project(title: "E2E", mode: .scripted, rawScript: script, chapters: chapters, sessions: [session])

        let asr = WhisperASRService()
        let prompt = WhisperASRService.buildBilingualPrompt(from: project)
        let segments = try await asr.transcribe(wav16kURL: wav16k, vadSegments: mergedVAD, prompt: prompt, tools: tools)
        print("E2E ASR segments:", segments.map { "[\(String(format: "%.2f", $0.startTime))–\(String(format: "%.2f", $0.endTime))] \($0.text) (words: \($0.words.count))" })
        XCTAssertGreaterThanOrEqual(segments.count, 3)

        // 3. Script Alignment & Quality Scoring
        ScriptAligner.alignSession(project: &project, sessionId: session.id, asrSegments: segments, vadSegments: mergedVAD)
        TakeQualityScorer.scoreProject(&project) { _ in sessionWAV }

        let introLines = project.chapters[0].lines
        XCTAssertGreaterThanOrEqual(introLines[0].takes.count, 1)
        XCTAssertGreaterThanOrEqual(introLines[1].takes.count, 1)
        XCTAssertGreaterThanOrEqual(project.chapters[1].lines[0].takes.count, 1)
        XCTAssertFalse(introLines[1].selectedTake?.words.isEmpty ?? true)

        // 4. Chapter split WAV + SRT export
        let wavOut = tempDir.appendingPathComponent("export_wav")
        let wavResult = try AudioExporter.export(
            project: project,
            request: ExportRequest(format: .wav, mode: .splitByChapter, includeSRT: true, destinationURL: wavOut)
        ) { _ in sessionWAV }
        XCTAssertEqual(wavResult.outputFiles.count, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wavOut.appendingPathComponent("01_intro.wav").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: wavOut.appendingPathComponent("02_vocab.wav").path))
        XCTAssertEqual(wavResult.measuredLUFS, -14.0, accuracy: 2.0)

        // 5. Combined M4A + SRT export
        let m4aURL = tempDir.appendingPathComponent("combined.m4a")
        let m4aResult = try AudioExporter.export(
            project: project,
            request: ExportRequest(format: .m4a, mode: .combined, includeSRT: true, destinationURL: m4aURL)
        ) { _ in sessionWAV }
        XCTAssertEqual(m4aResult.outputFiles.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: m4aURL.path))
        let m4aSize = (try FileManager.default.attributesOfItem(atPath: m4aURL.path)[.size] as? Int) ?? 0
        XCTAssertGreaterThan(m4aSize, 10000)

        print("E2E SUCCESS! Exported LUFS:", wavResult.measuredLUFS, "M4A bytes:", m4aSize)
    }
}
