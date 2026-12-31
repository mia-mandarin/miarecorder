import XCTest
@testable import MiaCore

final class ScriptAlignerTests: XCTestCase {
    func testContinuousRetakeAlignmentWithoutHotkeys() {
        let script = """
        大家好，欢迎来到今天的课程。
        今天我们学习不好意思这个词。
        """
        let chapters = ScriptParser.parse(rawText: script, treatBracketsAsNotes: true)
        let sessionId = UUID()
        var project = Project(
            title: "Test",
            mode: .scripted,
            rawScript: script,
            chapters: chapters,
            sessions: [RecordingSession(id: sessionId, audioFilename: "a.wav", duration: 15)]
        )

        let segments = [
            ASRSegment(startTime: 0.5, endTime: 2.5, text: "大家好，欢迎来到今天的课程。", words: []),
            // Stumble / partial retake of line 2
            ASRSegment(startTime: 3.5, endTime: 4.9, text: "今天我们学习不", words: []),
            // Full clean retake of line 2
            ASRSegment(startTime: 5.8, endTime: 8.6, text: "今天我们学习不好意思这个词。", words: [
                WordToken(text: "今天", startTime: 5.8, endTime: 6.2),
                WordToken(text: "我们", startTime: 6.2, endTime: 6.6),
                WordToken(text: "学习", startTime: 6.6, endTime: 7.0),
                WordToken(text: "不好意思", startTime: 7.0, endTime: 7.8),
                WordToken(text: "这个词", startTime: 7.8, endTime: 8.6, followedBySentenceBreak: true)
            ]),
            // Substantial ad-lib
            ASRSegment(startTime: 9.5, endTime: 12.2, text: "顺便说一下这个词在餐厅特别常用", words: [])
        ]

        ScriptAligner.alignSession(project: &project, sessionId: sessionId, asrSegments: segments)

        let allLines = project.allLines
        XCTAssertEqual(allLines.count, 3) // 2 scripted + 1 ad-lib
        XCTAssertEqual(allLines[0].takes.count, 1)
        XCTAssertEqual(allLines[1].takes.count, 2, "takes=\(allLines[1].takes.map { ($0.trimStart, $0.trimEnd, $0.transcript, $0.effectiveTranscript) })")
        // Defaults to the complete final retake
        XCTAssertEqual(allLines[1].selectedTakeId, allLines[1].takes[1].id)
        XCTAssertEqual(allLines[1].selectedTake?.words.count, 5)
        XCTAssertTrue(allLines[2].isAdLib)
    }

    func testStarEventOverridesDefaultSelection() {
        let script = "今天天气真好。\n我们去公园散步吧。"
        let chapters = ScriptParser.parse(rawText: script, treatBracketsAsNotes: true)
        let line1Id = chapters[0].lines[0].id
        let sessionId = UUID()
        var project = Project(
            title: "StarTest",
            mode: .scripted,
            rawScript: script,
            chapters: chapters,
            sessions: [RecordingSession(id: sessionId, audioFilename: "a.wav", duration: 10)],
            events: [
                RecordingEvent(sessionId: sessionId, timestamp: 2.3, kind: .starLast(line1Id))
            ]
        )

        let segments = [
            ASRSegment(startTime: 0.5, endTime: 2.0, text: "今天天气真好。", words: []),
            ASRSegment(startTime: 3.0, endTime: 4.5, text: "今天天气真好。", words: [])
        ]

        ScriptAligner.alignSession(project: &project, sessionId: sessionId, asrSegments: segments)
        let line1 = project.chapters[0].lines[0]
        XCTAssertEqual(line1.takes.count, 2)
        XCTAssertTrue(line1.takes[0].isStarred)
        XCTAssertFalse(line1.takes[1].isStarred)
        XCTAssertEqual(line1.selectedTakeId, line1.takes[0].id)
    }

    func testFreeformDeduplication() {
        let sessionId = UUID()
        var project = Project(
            title: "Freeform",
            mode: .freeform,
            sessions: [RecordingSession(id: sessionId, audioFilename: "a.wav", duration: 12)]
        )
        let segments = [
            ASRSegment(startTime: 0.5, endTime: 2.5, text: "Hello everyone welcome to my channel", words: []),
            ASRSegment(startTime: 3.0, endTime: 5.2, text: "Hello everyone welcome to my channel today", words: []),
            ASRSegment(startTime: 6.5, endTime: 8.5, text: "今天我们学习五个生词", words: [])
        ]
        ScriptAligner.alignSession(project: &project, sessionId: sessionId, asrSegments: segments)
        XCTAssertEqual(project.allLines.count, 2)
        XCTAssertEqual(project.allLines[0].takes.count, 2)
        XCTAssertEqual(project.allLines[0].selectedTakeId, project.allLines[0].takes[1].id)
    }

    func testMultiSentenceInSingleSegmentAndFuzzyCompoundMatch() {
        let script = """
        What do a fish and a river have in common?
        They all use the same measure word: 条.
        """
        let chapters = ScriptParser.parse(rawText: script, treatBracketsAsNotes: true)
        let sessionId = UUID()
        var project = Project(
            title: "MultiSeg",
            mode: .scripted,
            rawScript: script,
            chapters: chapters,
            sessions: [RecordingSession(id: sessionId, audioFilename: "a.wav", duration: 12)]
        )

        // Single Whisper segment spanning two script sentences + fuzzy "mashwords" -> "measure word"
        let words: [WordToken] = [
            WordToken(text: "What", startTime: 0.5, endTime: 0.7),
            WordToken(text: "do", startTime: 0.7, endTime: 0.9),
            WordToken(text: "a", startTime: 0.9, endTime: 1.0),
            WordToken(text: "fish", startTime: 1.0, endTime: 1.3),
            WordToken(text: "and", startTime: 1.3, endTime: 1.5),
            WordToken(text: "a", startTime: 1.5, endTime: 1.6),
            WordToken(text: "river", startTime: 1.6, endTime: 2.0),
            WordToken(text: "have", startTime: 2.0, endTime: 2.2),
            WordToken(text: "in", startTime: 2.2, endTime: 2.4),
            WordToken(text: "common", startTime: 2.4, endTime: 2.9, followedBySentenceBreak: true),
            WordToken(text: "They", startTime: 3.1, endTime: 3.3),
            WordToken(text: "all", startTime: 3.3, endTime: 3.5),
            WordToken(text: "use", startTime: 3.5, endTime: 3.7),
            WordToken(text: "the", startTime: 3.7, endTime: 3.8),
            WordToken(text: "same", startTime: 3.8, endTime: 4.1),
            WordToken(text: "mashwords", startTime: 4.1, endTime: 4.9),
            WordToken(text: "条", startTime: 5.0, endTime: 5.4, followedBySentenceBreak: true)
        ]
        let segments = [
            ASRSegment(startTime: 0.5, endTime: 5.4, text: "What do a fish and a river have in common? They all use the same mashwords 条.", words: words)
        ]

        ScriptAligner.alignSession(project: &project, sessionId: sessionId, asrSegments: segments)
        let lines = project.chapters[0].lines
        XCTAssertEqual(lines.count, 2)
        XCTAssertNotNil(lines[0].selectedTake)
        XCTAssertNotNil(lines[1].selectedTake)
        XCTAssertLessThan(lines[0].selectedTake!.endTime, 3.1)
        XCTAssertGreaterThan(lines[1].selectedTake!.startTime, 2.9)
    }

    func testOutOfOrderRetakeDiscoveryAndExcludedLongSilence() {
        let script = """
        Check out my Chinese measure words series.
        See you in the next video!
        """
        let chapters = ScriptParser.parse(rawText: script, treatBracketsAsNotes: true)
        let sessionId = UUID()
        var project = Project(
            title: "OutOfOrder",
            mode: .scripted,
            rawScript: script,
            chapters: chapters,
            sessions: [RecordingSession(id: sessionId, audioFilename: "a.wav", duration: 20)]
        )

        let segs = [
            ASRSegment(startTime: 1.0, endTime: 3.5, text: "Check out my Chinese measure words series.", words: []),
            ASRSegment(startTime: 4.2, endTime: 6.0, text: "See you in the next video!", words: []),
            // Re-recorded line 1 AFTER line 2!
            ASRSegment(startTime: 9.0, endTime: 11.4, text: "Check out my Chinese measure words series.", words: [])
        ]

        ScriptAligner.alignSession(project: &project, sessionId: sessionId, asrSegments: segs)
        let line1 = project.chapters[0].lines[0]
        let line2 = project.chapters[0].lines[1]
        XCTAssertEqual(line1.takes.count, 2)
        XCTAssertEqual(line1.selectedTakeId, line1.takes[1].id)
        XCTAssertEqual(line2.takes.count, 1)
    }

    func testSenseVoiceFIFOMultiFileParsing() {
        let sampleOutput = """
        /tmp/chunk_0000.wav
        ----
        /tmp/chunk_0001.wav
        ----
        {"lang": "<|en|>", "event": "<|Speech|>", "text": "HELLO", "tokens": ["H","E","L","L","O"], "timestamps": [0.1,0.2,0.3,0.4,0.5]}
        {"lang": "<|zh|>", "event": "<|Speech|>", "text": "你好", "tokens": ["你","好"], "timestamps": [0.2,0.5]}
        """
        let utterances = SenseVoiceASRService.parseSherpaOutput(sampleOutput)
        XCTAssertEqual(utterances.count, 2)
        XCTAssertEqual(utterances[0].filename, "/tmp/chunk_0000.wav")
        XCTAssertEqual(utterances[0].text, "HELLO")
        XCTAssertEqual(utterances[1].filename, "/tmp/chunk_0001.wav")
        XCTAssertEqual(utterances[1].text, "你好")
    }

    func testGotohAffineGapMutesFalseStartBlockWithoutHeuristics() {
        let spoken = "memorize I'd like you to think of them"
        let words: [WordToken] = [
            WordToken(text: "memorize", startTime: 0.0, endTime: 0.6),
            WordToken(text: "i'", startTime: 0.7, endTime: 0.9),
            WordToken(text: "le", startTime: 0.9, endTime: 1.1),
            WordToken(text: "you", startTime: 1.1, endTime: 1.3),
            WordToken(text: "to", startTime: 1.3, endTime: 1.5),
            WordToken(text: "i'd", startTime: 1.9, endTime: 2.2),
            WordToken(text: "like", startTime: 2.2, endTime: 2.5),
            WordToken(text: "you", startTime: 2.5, endTime: 2.7),
            WordToken(text: "to", startTime: 2.7, endTime: 2.9),
            WordToken(text: "think", startTime: 2.9, endTime: 3.3),
            WordToken(text: "of", startTime: 3.3, endTime: 3.5),
            WordToken(text: "them", startTime: 3.5, endTime: 3.9)
        ]
        var take = Take(sessionId: UUID(), startTime: 0.0, endTime: 3.9, words: words)
        ScriptAligner.refineTakeWordMuting(take: &take, spokenText: spoken)

        let kept = take.words.filter { !$0.isMuted }.map(\.text)
        let muted = take.words.filter(\.isMuted).map(\.text)
        XCTAssertEqual(muted, ["i'", "le", "you", "to"])
        XCTAssertEqual(kept, ["memorize", "i'd", "like", "you", "to", "think", "of", "them"])
        XCTAssertEqual(take.words[0].matchedRefIndex, 0)
        XCTAssertNil(take.words[1].matchedRefIndex)
        XCTAssertEqual(take.words[5].matchedRefIndex, 1)
    }

    func testMultiSpanTakeExtractionAndDuration() {
        let sr = 16000.0
        var samples = [Float](repeating: 0, count: Int(sr * 5.0))
        for i in Int(0.5 * sr)..<Int(1.0 * sr) { samples[i] = 0.25 * Float(sin(2.0 * .pi * 440.0 * Double(i) / sr)) }
        for i in Int(3.0 * sr)..<Int(3.6 * sr) { samples[i] = 0.25 * Float(sin(2.0 * .pi * 440.0 * Double(i) / sr)) }

        let take = Take(
            sessionId: UUID(),
            startTime: 0.5,
            endTime: 3.6,
            spans: [
                AudioSpan(startTime: 0.5, endTime: 1.0, pauseAfterMs: 180),
                AudioSpan(startTime: 3.0, endTime: 3.6, pauseAfterMs: 0)
            ]
        )
        XCTAssertTrue(take.isMultiSpan)
        XCTAssertEqual(take.duration, 1.28, accuracy: 0.01)
        let extracted = AudioDSP.extractCleanTakeSamples(take: take, sessionSamples: samples, sampleRate: sr, crossfadeMs: 10)
        XCTAssertEqual(Double(extracted.count) / sr, 1.28, accuracy: 0.03)
    }

    func testBilingualTokenizeExpandsCardinalNumbers() {
        XCTAssertEqual(
            BilingualText.tokenize("Chinese has over 200 measure words"),
            ["chinese", "has", "over", "two", "hundred", "measure", "words"]
        )
        XCTAssertEqual(
            BilingualText.tokenize("Mastering around 30 common ones"),
            ["mastering", "around", "thirty", "common", "ones"]
        )
        XCTAssertEqual(
            BilingualText.tokenize("3只猫"),
            ["三", "只", "猫"]
        )
    }

    func testSingleCJKPhoneticAlignmentPreservesStartMiddleAndFinalChars() {
        let chId = UUID()
        let sid = UUID()

        // 1. Sentence-start single CJK char ("个 is very useful") heard phonetically as "g is very useful"
        let startLine = ScriptLine(chapterId: chId, text: "个 is very useful.", spokenText: "个 is very useful.")
        // 2. Sentence-middle single CJK char ("With 朵 we focus on blossom") heard as "with door we focus on blossom"
        let midLine = ScriptLine(chapterId: chId, text: "With 朵 we focus on blossom.", spokenText: "With 朵 we focus on blossom.")
        // 3. Sentence-end single CJK char after pause ("switch to another lens: 张.") heard as "switch to another lens zhng"
        let endLine = ScriptLine(chapterId: chId, text: "switch to another lens: 张.", spokenText: "switch to another lens: 张.")

        var project = Project(
            title: "CJKTest",
            mode: .scripted,
            chapters: [Chapter(id: chId, title: "01", lines: [startLine, midLine, endLine])],
            sessions: [RecordingSession(id: sid, audioFilename: "s.wav", sampleRate: 48000, duration: 20.0)]
        )

        func makeWords(_ items: [(String, Double, Double)]) -> [WordToken] {
            items.map { WordToken(text: $0.0, startTime: $0.1, endTime: $0.2, confidence: 0.9) }
        }

        let segs = [
            ASRSegment(startTime: 0.5, endTime: 2.0, text: "g is very useful", words: makeWords([
                ("g", 0.5, 0.7), ("is", 0.72, 0.9), ("very", 0.95, 1.3), ("useful", 1.35, 1.9)
            ])),
            ASRSegment(startTime: 3.5, endTime: 6.0, text: "with door we focus on blossom", words: makeWords([
                ("with", 3.5, 3.8), ("door", 3.85, 4.1), ("we", 4.15, 4.3), ("focus", 4.35, 4.8), ("on", 4.85, 5.0), ("blossom", 5.05, 5.8)
            ])),
            ASRSegment(startTime: 7.5, endTime: 10.2, text: "switch to another lens zhng", words: makeWords([
                ("switch", 7.5, 7.9), ("to", 7.95, 8.1), ("another", 8.15, 8.6), ("lens", 8.65, 9.0), ("zhng", 9.45, 9.9)
            ]))
        ]

        ScriptAligner.alignSession(project: &project, sessionId: sid, asrSegments: segs, secondaryASRSegments: segs)

        for (i, label) in [(0, "start 个"), (1, "mid 朵"), (2, "end 张")] {
            let line = project.chapters[0].lines[i]
            let take = line.selectedTake
            XCTAssertNotNil(take, "Expected take for \(label)")
            if let take {
                let refTokens = BilingualText.tokenize(line.spokenText)
                let covered = ScriptAligner.coveredRefIndices(of: take, refTokens: refTokens)
                XCTAssertEqual(covered.count, refTokens.count, "All tokens should be covered for \(label); covered=\(covered), eff=\(take.effectiveTranscript)")
            }
        }
    }

    func testHardMaxEndClampsBoundaryRefinerAgainstDiscardedNextWord() {
        let sr = 16000.0
        var samples = [Float](repeating: 0, count: Int(sr * 5.0))
        // Sentence 1 real speech: 0.50 .. 1.80
        for i in Int(0.50 * sr)..<Int(1.80 * sr) {
            samples[i] = 0.25 * Float(sin(2.0 * .pi * 440.0 * Double(i) / sr))
        }
        // Discarded next word starting immediately at 1.92 .. 2.60 (no pause!)
        for i in Int(1.92 * sr)..<Int(2.60 * sr) {
            samples[i] = 0.30 * Float(sin(2.0 * .pi * 660.0 * Double(i) / sr))
        }
        // Sentence 2 selected take much later: 3.50 .. 4.30
        for i in Int(3.50 * sr)..<Int(4.30 * sr) {
            samples[i] = 0.25 * Float(sin(2.0 * .pi * 520.0 * Double(i) / sr))
        }

        let env = AcousticEnvelope.compute(samples: samples, sampleRate: sr, frameDuration: 0.01)
        let sid = UUID()
        let chId = UUID()
        let t1 = Take(sessionId: sid, startTime: 0.50, endTime: 1.85, trimStart: 0.50, trimEnd: 1.85, hardMaxEnd: 1.90, transcript: "at this point")
        let t2 = Take(sessionId: sid, startTime: 3.50, endTime: 4.30, transcript: "how many")
        var project = Project(
            title: "HardMaxEndTest",
            chapters: [Chapter(id: chId, title: "04", lines: [
                ScriptLine(chapterId: chId, text: "at this point", takes: [t1], selectedTakeId: t1.id),
                ScriptLine(chapterId: chId, text: "how many", takes: [t2], selectedTakeId: t2.id)
            ])],
            sessions: [RecordingSession(id: sid, audioFilename: "a.wav", sampleRate: sr, duration: 5.0)]
        )

        AudioBoundaryRefiner.refineSessionTakes(in: &project, sessionId: sid, envelope: env)
        let refined1 = project.chapters[0].lines[0].takes[0]
        XCTAssertLessThanOrEqual(refined1.trimEnd, 1.90, "hardMaxEnd must stop boundary refiner from bleeding into discarded next word")
    }

    func testSentenceBreakPenaltyPreventsShortLineStealingAcrossPause() {
        let chId = UUID()
        let sid = UUID()
        let l1 = ScriptLine(chapterId: chId, text: "In German, it's ein Fluss.", spokenText: "In German, it's ein Fluss.")
        let l2 = ScriptLine(chapterId: chId, text: "But in Chinese, we say 一条河.", spokenText: "But in Chinese, we say 一条河.")
        var project = Project(
            title: "BreakPenaltyTest",
            mode: .scripted,
            chapters: [Chapter(id: chId, title: "01", lines: [l1, l2])],
            sessions: [RecordingSession(id: sid, audioFilename: "s.wav", sampleRate: 48000, duration: 10.0)]
        )
        let segs = [
            ASRSegment(startTime: 0.5, endTime: 2.3, text: "in german it's i fl", words: [
                WordToken(text: "in", startTime: 0.5, endTime: 0.7, confidence: 0.9),
                WordToken(text: "german", startTime: 0.72, endTime: 1.2, confidence: 0.9),
                WordToken(text: "it's", startTime: 1.22, endTime: 1.5, confidence: 0.9),
                WordToken(text: "i", startTime: 1.52, endTime: 1.7, confidence: 0.9),
                WordToken(text: "fl", startTime: 1.85, endTime: 2.3, confidence: 0.9, followedBySentenceBreak: true)
            ]),
            ASRSegment(startTime: 3.2, endTime: 6.1, text: "but in chinese we say 一条河", words: [
                WordToken(text: "but", startTime: 3.2, endTime: 3.4, confidence: 0.9),
                WordToken(text: "in", startTime: 3.42, endTime: 3.6, confidence: 0.9),
                WordToken(text: "chinese", startTime: 3.62, endTime: 4.3, confidence: 0.9),
                WordToken(text: "we", startTime: 4.32, endTime: 4.5, confidence: 0.9),
                WordToken(text: "say", startTime: 4.52, endTime: 4.8, confidence: 0.9),
                WordToken(text: "一", startTime: 5.0, endTime: 5.2, confidence: 0.9),
                WordToken(text: "条", startTime: 5.3, endTime: 5.5, confidence: 0.9),
                WordToken(text: "河", startTime: 5.7, endTime: 6.0, confidence: 0.9)
            ])
        ]
        ScriptAligner.alignSession(project: &project, sessionId: sid, asrSegments: segs, secondaryASRSegments: segs)
        XCTAssertNotNil(project.chapters[0].lines[0].selectedTake)
        XCTAssertNotNil(project.chapters[0].lines[1].selectedTake, "Line 2 must not be swallowed across the 0.9s sentence break")
    }
}
