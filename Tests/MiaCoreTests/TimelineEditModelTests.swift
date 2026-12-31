import XCTest
@testable import MiaCore

final class TimelineEditModelTests: XCTestCase {
    func testMaterializeEditableSpansSplitsMutedWordsAndSnapshotsOriginal() {
        let sid = UUID()
        let chId = UUID()
        let words = [
            WordToken(text: "hello", startTime: 1.0, endTime: 1.4, isMuted: false),
            WordToken(text: "um", startTime: 1.5, endTime: 1.9, isMuted: true),
            WordToken(text: "world", startTime: 2.0, endTime: 2.6, isMuted: false)
        ]
        let take = Take(sessionId: sid, startTime: 0.9, endTime: 2.7, trimStart: 0.95, trimEnd: 2.65, transcript: "hello world", words: words)
        var project = Project(
            title: "MaterializeTest",
            chapters: [Chapter(id: chId, title: "01", lines: [
                ScriptLine(chapterId: chId, text: "hello world", takes: [take], selectedTakeId: take.id)
            ])],
            sessions: [RecordingSession(id: sid, audioFilename: "a.wav", sampleRate: 16000, duration: 5.0)]
        )

        TimelineEditModel.materializeEditableSpans(in: &project)
        let out = project.chapters[0].lines[0].takes[0]
        XCTAssertEqual(out.spans.count, 2)
        XCTAssertEqual(out.aiOriginalSpans?.count, 2)
        XCTAssertEqual(out.spans[0].startTime, 0.95, accuracy: 0.01)
        XCTAssertEqual(out.spans[0].endTime, 1.5, accuracy: 0.01)
        XCTAssertEqual(out.spans[1].startTime, 1.9, accuracy: 0.01)
        XCTAssertEqual(out.spans[1].endTime, 2.65, accuracy: 0.01)
        XCTAssertTrue(out.words.allSatisfy { !$0.isMuted }, "Muted flags should be cleared after materializing into explicit spans")
    }

    func testAnalyzeProjectWarningsFlagsAllFourCategoriesAndRespectsDismiss() {
        let sid = UUID()
        let chId = UUID()
        let sr = 16000.0
        var samples = [Float](repeating: 0, count: Int(sr * 12.0))
        // Tight speech running past right edge of line 2 (2.0..4.0s)
        for i in Int(2.0 * sr)..<Int(4.0 * sr) {
            samples[i] = 0.28 * Float(sin(2.0 * .pi * 400.0 * Double(i) / sr))
        }
        let env = AcousticEnvelope.compute(samples: samples, sampleRate: sr, frameDuration: 0.01)

        // Line 1: unmatched -> .missingWords
        let l1 = ScriptLine(chapterId: chId, text: "Missing line")
        // Line 2: tight right edge (cuts at 3.20s inside active speech) + clipping quality -> .tightEdge + .audioQuality
        let t2 = Take(
            sessionId: sid,
            startTime: 2.0,
            endTime: 3.2,
            trimStart: 2.0,
            trimEnd: 3.2,
            transcript: "hello world",
            words: [WordToken(text: "hello", startTime: 2.0, endTime: 2.5, matchedRefIndex: 0)],
            qualityDetails: TakeQualityDetails(snrDB: 22, clippingRatio: 0.02, alignmentConfidence: 0.9, pacingScore: 0.9)
        )
        let l2 = ScriptLine(chapterId: chId, text: "hello world", takes: [t2], selectedTakeId: t2.id)
        // Line 3: internal split -> .internalEdit
        let t3 = Take(
            sessionId: sid,
            startTime: 6.0,
            endTime: 9.0,
            spans: [AudioSpan(startTime: 6.0, endTime: 7.0, pauseAfterMs: 120), AudioSpan(startTime: 7.5, endTime: 8.8, pauseAfterMs: 0)],
            transcript: "one two",
            words: [
                WordToken(text: "one", startTime: 6.0, endTime: 6.8, matchedRefIndex: 0),
                WordToken(text: "two", startTime: 7.6, endTime: 8.6, matchedRefIndex: 1)
            ]
        )
        let l3 = ScriptLine(chapterId: chId, text: "one two", takes: [t3], selectedTakeId: t3.id)

        var project = Project(
            title: "WarnTest",
            chapters: [Chapter(id: chId, title: "01", lines: [l1, l2, l3])],
            sessions: [RecordingSession(id: sid, audioFilename: "a.wav", sampleRate: sr, duration: 12.0)]
        )

        TimelineEditModel.analyzeProjectWarnings(&project, envelopes: [sid: env])
        XCTAssertTrue(project.chapters[0].lines[0].activeWarnings.contains { $0.kind == .missingWords })
        XCTAssertTrue(project.chapters[0].lines[1].activeWarnings.contains { $0.kind == .tightEdge })
        XCTAssertTrue(project.chapters[0].lines[1].activeWarnings.contains { $0.kind == .audioQuality })
        XCTAssertTrue(project.chapters[0].lines[2].activeWarnings.contains { $0.kind == .internalEdit })

        project.chapters[0].lines[0].warningsDismissed = true
        XCTAssertTrue(project.chapters[0].lines[0].activeWarnings.isEmpty)
    }

    func testBuildChapterParagraphsSplitsAtLongSilenceAndKeepsAllClips() {
        let sid = UUID()
        let chId = UUID()
        var lines: [ScriptLine] = []
        // 8 lines across ~70s with 4.5s silences between blocks
        let times: [(Double, Double)] = [
            (1.0, 5.0), (5.4, 9.0), (9.5, 13.0),
            (18.0, 23.0), (23.4, 28.0), (28.5, 33.0),
            (38.0, 44.0), (44.5, 51.0)
        ]
        for (i, (s, e)) in times.enumerated() {
            let t = Take(sessionId: sid, startTime: s, endTime: e, spans: [AudioSpan(startTime: s, endTime: e, pauseAfterMs: 0)], transcript: "line \(i)")
            lines.append(ScriptLine(chapterId: chId, text: "line \(i)", takes: [t], selectedTakeId: t.id))
        }
        let ch = Chapter(id: chId, title: "01", lines: lines)
        let paragraphs = TimelineEditModel.buildChapterParagraphs(
            chapter: ch,
            chapterIndex: 0,
            allChapters: [ch],
            sessions: [RecordingSession(id: sid, audioFilename: "a.wav", sampleRate: 48000, duration: 55.0)]
        )
        XCTAssertGreaterThanOrEqual(paragraphs.count, 3)
        let totalClips = paragraphs.reduce(0) { $0 + $1.clips.count }
        XCTAssertEqual(totalClips, 8)
    }

    func testManuallyEditedTakeRendersStrictlyWYSIWYG() {
        let sr = 16000.0
        var samples = [Float](repeating: 0, count: Int(sr * 3.0))
        // Put a 0.70s silence inside the span — manual WYSIWYG mode must NOT collapse it!
        for i in Int(0.2 * sr)..<Int(0.6 * sr) { samples[i] = 0.25 * Float(sin(2.0 * .pi * 300.0 * Double(i) / sr)) }
        for i in Int(1.3 * sr)..<Int(1.8 * sr) { samples[i] = 0.25 * Float(sin(2.0 * .pi * 300.0 * Double(i) / sr)) }

        let manualTake = Take(
            sessionId: UUID(),
            startTime: 0.2,
            endTime: 1.8,
            spans: [AudioSpan(startTime: 0.2, endTime: 1.8, pauseAfterMs: 0)],
            isManuallyEdited: true,
            words: [WordToken(text: "skip", startTime: 0.3, endTime: 0.5, isMuted: true)]
        )
        let extracted = AudioDSP.extractCleanTakeSamples(take: manualTake, sessionSamples: samples, sampleRate: sr)
        XCTAssertEqual(Double(extracted.count) / sr, 1.60, accuracy: 0.02)
    }

    func testSessionPeakCacheSlicesAccurately() {
        let cache = SessionPeakCache(
            peaksPerSecond: 10,
            peaks: (0..<100).map { Float($0) / 100.0 },
            duration: 10.0,
            sampleRate: 48000
        )
        let slice = cache.slicePeaks(startTime: 5.0, endTime: 10.0, targetBins: 10)
        XCTAssertEqual(slice.count, 10)
        XCTAssertGreaterThan(slice.last ?? 0, slice.first ?? 1)
    }

    func testProjectBackwardCompatibleDecodingWithoutNewFields() throws {
        let legacyLineJSON = """
        {
          "id": "33333333-3333-3333-3333-333333333333",
          "chapterId": "22222222-2222-2222-2222-222222222222",
          "text": "Hello",
          "takes": [{
            "sessionId": "44444444-4444-4444-4444-444444444444",
            "startTime": 1.0,
            "endTime": 2.0,
            "spans": [{ "startTime": 1.0, "endTime": 2.0, "pauseAfterMs": 100 }]
          }]
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(ScriptLine.self, from: legacyLineJSON)
        XCTAssertEqual(decoded.warnings.count, 0)
        XCTAssertFalse(decoded.warningsDismissed)
        XCTAssertFalse(decoded.takes[0].isManuallyEdited)
        XCTAssertNil(decoded.takes[0].aiOriginalSpans)
        XCTAssertEqual(decoded.takes[0].spans.count, 1)
    }

    func testFullRawParagraphsCoverWholeRecordingAndNeverCutThroughClips() {
        let sid = UUID(), chId = UUID()
        let span = AudioSpan(startTime: 28, endTime: 33, pauseAfterMs: 0)
        let take = Take(sessionId: sid, startTime: 28, endTime: 33, trimStart: 28, trimEnd: 33, spans: [span], isManuallyEdited: true, transcript: "a")
        let matched = ScriptLine(chapterId: chId, text: "a", takes: [take], selectedTakeId: take.id)
        let l2 = ScriptLine(chapterId: chId, text: "b"), l3 = ScriptLine(chapterId: chId, text: "c")
        let chapter = Chapter(id: chId, title: "01", lines: [matched, l2, l3])
        let session = RecordingSession(id: sid, audioFilename: "a.wav", duration: 600)

        let ps = TimelineEditModel.buildFullRawParagraphs(chapter: chapter, allChapters: [chapter], sessions: [session], focusedLineId: l3.id)
        XCTAssertEqual(ps.first?.startTime, 0)
        XCTAssertEqual(ps.last?.endTime, 600)
        for (a, b) in zip(ps, ps.dropFirst()) { XCTAssertEqual(a.endTime, b.startTime) }
        XCTAssertEqual(ps[0].endTime, 33, "window extends past the clip instead of splitting it")
        XCTAssertEqual(ps.flatMap(\.clips).count, 1)
        XCTAssertEqual(ps[1].lineIds, [l3.id], "later windows show the focused unmatched line")
        XCTAssertEqual(Set(ps.map(\.id)).count, ps.count)
    }

    func testFullRawParagraphsRouteRecordingsToChaptersByFilename() {
        let c0 = Chapter(title: "00_Opening", explicitFilename: "00_Opening.wav", lines: [])
        let c1 = Chapter(title: "01_Why", explicitFilename: "01_Why.wav", lines: [])
        let s0 = RecordingSession(audioFilename: "x.wav", duration: 10, sourceFilename: "00_Opening.wav.m4a")
        let s1 = RecordingSession(audioFilename: "y.wav", duration: 10, sourceFilename: "01_Why(1).wav")
        let extra = RecordingSession(audioFilename: "z.wav", duration: 10, sourceFilename: "pickup.m4a")
        func sessions(_ c: Chapter) -> [UUID] {
            TimelineEditModel.buildFullRawParagraphs(chapter: c, allChapters: [c0, c1], sessions: [s0, s1, extra]).map(\.sessionId)
        }
        XCTAssertEqual(sessions(c0), [s0.id, extra.id])
        XCTAssertEqual(sessions(c1), [s1.id, extra.id])
    }

    func testSessionsSavedBeforeSourceFilenameStillDecode() throws {
        let json = #"{"id":"\#(UUID().uuidString)","audioFilename":"a.wav","sampleRate":48000,"duration":1,"createdAt":0}"#
        XCTAssertNil(try JSONDecoder().decode(RecordingSession.self, from: Data(json.utf8)).sourceFilename)
    }

    func testImportRecordingRemovesOutputOnFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("miarec_import_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appendingPathComponent("good.wav"), bad = dir.appendingPathComponent("bad.wav")
        let out = dir.appendingPathComponent("out.wav")
        try AudioDSP.writeMonoWAV(samples: [Float](repeating: 0.1, count: 44100 * 2), sampleRate: 44100, to: good, bitDepth: 16)
        try Data("not audio".utf8).write(to: bad)

        XCTAssertEqual(try AudioResampler.importRecording(from: good, to: out), 2.0, accuracy: 0.05)
        XCTAssertThrowsError(try AudioResampler.importRecording(from: bad, to: out))
        let empty = dir.appendingPathComponent("empty.wav"), out2 = dir.appendingPathComponent("out2.wav")
        try AudioDSP.writeMonoWAV(samples: [], sampleRate: 48000, to: empty, bitDepth: 16)
        XCTAssertThrowsError(try AudioResampler.importRecording(from: empty, to: out2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: out2.path))
    }

    func testPreferChapterRecordingsSwitchesOnlyWhenOwnTakeExists() {
        let own = RecordingSession(audioFilename: "x.wav", duration: 10, sourceFilename: "00_A.m4a")
        let other = RecordingSession(audioFilename: "y.wav", duration: 10, sourceFilename: "01_B.m4a")
        let cid = UUID()
        let ownTake = Take(sessionId: own.id, startTime: 0, endTime: 1, transcript: "hi")
        let otherTake = Take(sessionId: other.id, startTime: 0, endTime: 1, transcript: "hi")
        var project = Project(chapters: [
            Chapter(id: cid, title: "00_A", lines: [
                ScriptLine(chapterId: cid, text: "hi", takes: [ownTake, otherTake], selectedTakeId: otherTake.id),
                ScriptLine(chapterId: cid, text: "yo", takes: [otherTake], selectedTakeId: otherTake.id)
            ]),
            Chapter(title: "01_B", lines: [])
        ], sessions: [own, other])
        TimelineEditModel.preferChapterRecordings(in: &project)
        XCTAssertEqual(project.chapters[0].lines[0].selectedTakeId, ownTake.id)
        XCTAssertEqual(project.chapters[0].lines[1].selectedTakeId, otherTake.id)
    }

    func testPlaybackAndExportProduceIdenticalSamples() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("miarec_edit_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = (0..<48000 * 8).map { Float(0.3 * sin(Double($0) * 0.03)) }
        try AudioDSP.writeMonoWAV(samples: source, sampleRate: 48000, to: url, bitDepth: 24)
        let sid = UUID(), chId = UUID()
        func line(_ spans: [AudioSpan], manual: Bool, pause: Int? = nil) -> ScriptLine {
            let t = Take(sessionId: sid, startTime: spans[0].startTime, endTime: spans.last!.endTime, spans: spans,
                         aiOriginalSpans: spans, isManuallyEdited: manual, transcript: "a")
            return ScriptLine(chapterId: chId, text: "a", takes: [t], selectedTakeId: t.id, customPauseAfterMs: pause)
        }
        // Script order differs from recording order, and the first line has an internal cut
        let lines = [
            line([AudioSpan(startTime: 4, endTime: 4.5), AudioSpan(startTime: 5, endTime: 6)], manual: false),
            line([AudioSpan(startTime: 1, endTime: 2)], manual: true, pause: 200),
            line([AudioSpan(startTime: 2.5, endTime: 3)], manual: false)
        ]
        let session = RecordingSession(id: sid, audioFilename: "a.wav", sampleRate: 48000, duration: 8)
        for (pause, seconds) in [(0, 3.2), (300, 3.5)] {
            let polish = PolishSettings(enableDenoise: false, enableLoudnessNorm: false, interSentencePauseMs: pause)
            let exported = AudioExporter.renderLinesAudio(lines: lines, sessions: [session], polish: polish) { _ in url }.audio
            let clips = lines.flatMap { l -> [EditableClipRef] in
                let spans = l.selectedTake!.effectiveSpans
                return spans.enumerated().map { i, sp in
                    EditableClipRef(chapterId: chId, lineId: l.id, takeId: l.takes[0].id, spanId: sp.id, sessionId: sid,
                                    startTime: sp.startTime, endTime: sp.endTime,
                                    pauseAfterMs: i < spans.count - 1 ? sp.pauseAfterMs : (l.customPauseAfterMs ?? -1),
                                    lineText: "", isManualAdLib: false, hasWarning: false, canResetToAI: false)
                }
            }
            let played = try XCTUnwrap(AudioPlayer.assembleEditedClips(
                clips: clips, fromRawTime: 0, defaultPauseMs: pause, keepsOrder: true, sessionURLProvider: { _ in url }
            ))
            XCTAssertEqual(Double(exported.count) / 48000, seconds, accuracy: 0.001)
            XCTAssertEqual(played.samples.count, exported.count)
            XCTAssertLessThan(zip(played.samples, exported).map { abs($0 - $1) }.max() ?? 1, 1e-6)
            // Every pause is pure silence, and the playhead stays put during it
            for gap in played.map where gap.spanId == nil {
                XCTAssertEqual(gap.rawStart, gap.rawEnd)
                let range = Int((gap.outStart * 48000).rounded())..<Int((gap.outEnd * 48000).rounded())
                XCTAssertTrue(exported[range].allSatisfy { $0 == 0 })
            }
        }
    }

    func testUntouchedPauseDefaultsMigrateButChosenValuesSurvive() throws {
        func decode(_ pause: Int) throws -> PolishSettings {
            let json = #"{"enableDenoise":true,"enableLoudnessNorm":true,"targetLUFS":-14,"interSentencePauseMs":\#(pause),"crossfadeMs":20,"trimSilence":true}"#
            return try JSONDecoder().decode(PolishSettings.self, from: Data(json.utf8))
        }
        XCTAssertEqual(PolishSettings().interSentencePauseMs, 50)
        XCTAssertEqual(try decode(350).interSentencePauseMs, 50)
        XCTAssertEqual(try decode(500).interSentencePauseMs, 500)
        // 0 was briefly the default; one set since then is the user's own
        XCTAssertEqual(try JSONDecoder().decode(PolishSettings.self, from: Data(#"{"sentencePauseMs":0}"#.utf8)).interSentencePauseMs, 50)
        for pause in [0, 350] {
            let chosen = PolishSettings(interSentencePauseMs: pause)
            XCTAssertEqual(try JSONDecoder().decode(PolishSettings.self, from: JSONEncoder().encode(chosen)), chosen)
        }
    }
}
