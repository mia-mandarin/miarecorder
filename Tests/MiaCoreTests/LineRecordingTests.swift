import AVFoundation
import XCTest
@testable import MiaCore

final class LineRecordingTests: XCTestCase {
    private let sr = 48000.0

    private func tone(_ seconds: Double, level: Float = 0.2) -> [Float] {
        (0..<Int(seconds * sr)).map { level * sinf(Float($0) * 2 * .pi * 220 / Float(sr)) }
    }

    private func line(_ text: String, takes: [Take] = []) -> ScriptLine {
        ScriptLine(chapterId: UUID(), text: text, spokenText: text, takes: takes, selectedTakeId: takes.last?.id)
    }

    private func take(_ session: UUID, _ start: Double, _ end: Double, starred: Bool = false, manual: Bool = false, recorded: Bool = true) -> Take {
        Take(sessionId: session, startTime: start, endTime: end, isManuallyEdited: manual, isStarred: starred, isLineRecorded: recorded)
    }

    private func words(_ text: String, from start: Double, step: Double = 0.4) -> ASRSegment {
        let tokens = text.split(separator: " ").enumerated().map { i, w in
            WordToken(text: String(w), startTime: start + Double(i) * step, endTime: start + Double(i + 1) * step - 0.05, confidence: 0.9)
        }
        return ASRSegment(startTime: start, endTime: tokens.last!.endTime, text: text, words: tokens)
    }

    func testReadsRecordingWhileItIsStillBeingWritten() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let samples = tone(1.0)
        var file: AVAudioFile? = try AVAudioFile(
            forWriting: url, settings: AudioRecorder.fileSettings(sampleRate: sr), commonFormat: .pcmFormatFloat32, interleaved: false
        )
        let buffer = AVAudioPCMBuffer(pcmFormat: file!.processingFormat, frameCapacity: 48000)!
        buffer.frameLength = 48000
        buffer.floatChannelData![0].update(from: samples, count: samples.count)
        try file!.write(from: buffer)

        let live = try AudioRecorder.readRecorded(from: url, startTime: 0.25, endTime: 0.75)
        XCTAssertEqual(live.samples.count, 24000)
        for i in stride(from: 0, to: 24000, by: 37) { XCTAssertEqual(live.samples[i], samples[12000 + i], accuracy: 1e-6) }

        file = nil
        XCTAssertEqual(try AudioRecorder.readRecorded(from: url, startTime: 0.25, endTime: 0.75).samples, live.samples)
        XCTAssertEqual(try AudioDSP.readSlice(from: url, startTime: 0.25, endTime: 0.75).samples, live.samples)
    }

    func testTakeIsTrimmedToSpeechAndSkipsMutedLookup() throws {
        let quiet = [Float](repeating: 0.0005, count: Int(sr))
        let segment = LineSegment(lineId: UUID(), startTime: 10, endTime: 14)
        let take = try XCTUnwrap(LineRecording.makeTake(
            segment: segment, sessionId: UUID(), samples: quiet + tone(2) + quiet, sampleRate: sr,
            transcript: "x", excluded: [(11.8, 12.2)]
        ))
        XCTAssertEqual(take.trimStart, 10.88, accuracy: 0.03)
        XCTAssertEqual(take.trimEnd, 13.20, accuracy: 0.03)
        XCTAssertEqual(take.spans.count, 2)
        XCTAssertEqual(take.spans[0].endTime, 11.8, accuracy: 1e-9)
        XCTAssertEqual(take.spans[1].startTime, 12.2, accuracy: 1e-9)
        XCTAssertNil(LineRecording.makeTake(segment: segment, sessionId: UUID(), samples: quiet, sampleRate: sr, transcript: ""))
    }

    func testPlaysTakeFromLaterInTheSession() throws {
        let session = tone(6)
        for spans in [[AudioSpan(startTime: 3, endTime: 4)], [AudioSpan(startTime: 3, endTime: 3.5), AudioSpan(startTime: 4, endTime: 4.5)], []] {
            let take = Take(sessionId: UUID(), startTime: 2, endTime: 5, trimStart: 3, trimEnd: 4, spans: spans, aiOriginalSpans: spans)
            let audio = try XCTUnwrap(AudioPlayer.assembleTake(take, crossfadeMs: 20) { from, to in
                AudioBufferData(samples: Array(session[Int(from * sr)..<Int(to * sr)]), sampleRate: sr)
            })
            XCTAssertEqual(Double(audio.samples.count) / sr, 1, accuracy: 0.15)
        }
    }

    func testLatestTakeIsUsedUntilOneIsChosen() {
        let session = UUID()
        let first = take(session, 0, 1), second = take(session, 1, 2), third = take(session, 2, 3), redo = take(session, 3, 4)
        let target = line("hello there")
        var project = Project(chapters: [Chapter(title: "c", lines: [target])])
        func current() -> ScriptLine { project.chapters[0].lines[0] }

        LineRecording.attach([(target.id, first), (target.id, second)], to: &project)
        XCTAssertEqual(current().selectedTakeId, second.id)
        project.updateLine(target.id) { $0.chooseTake(first.id) }
        LineRecording.attach([(target.id, third)], to: &project)
        XCTAssertEqual(current().selectedTakeId, first.id)
        LineRecording.attach([(target.id, redo)], to: &project, replacesChoice: true)
        XCTAssertEqual(current().selectedTakeId, redo.id)
        XCTAssertFalse(current().takes.contains(where: \.isStarred))
    }

    func testRunThroughIsDetectedAndUndoesItsTakes() {
        let old = take(UUID(), 0, 1, starred: true)
        let lines = [line("one two three", takes: [old]), line("four five six"), line("seven eight nine")]
        let session = UUID()
        XCTAssertTrue(LineRecording.isRunThrough(segments: [LineSegment(lineId: lines[0].id, startTime: 0, endTime: 60)], lines: lines))
        // A long pause for thought is not reading on
        XCTAssertFalse(LineRecording.isRunThrough(
            segments: [LineSegment(lineId: lines[0].id, startTime: 0, endTime: 60, speechDuration: 2)], lines: lines
        ))

        var project = Project(chapters: [Chapter(title: "c", lines: lines)])
        LineRecording.attach([(lines[0].id, take(session, 0, 60, starred: true))], to: &project)
        LineRecording.detach(sessionId: session, from: &project, before: lines)
        XCTAssertEqual(project.chapters[0].lines, lines)
    }

    func testPolishKeepsEachTakeInsideItsOwnPass() {
        let session = RecordingSession(audioFilename: "a.wav", sampleRate: 48000, duration: 10)
        let first = take(session.id, 0, 4), second = take(session.id, 4, 8)
        let a = line("welcome back to the show", takes: [first]), b = line("today we learn new words", takes: [second])
        var project = Project(chapters: [Chapter(title: "c", lines: [a, b])], sessions: [session])
        LineRecording.polish(project: &project, sessionId: session.id, asrSegments: [
            words("welcome back to the show", from: 1),
            words("today we learn new words", from: 5)
        ])
        LineRecording.finishPolish(in: &project)
        let lines = project.chapters[0].lines
        XCTAssertEqual(lines.map { $0.takes.map(\.id) }, [[first.id], [second.id]])
        XCTAssertEqual(lines[0].takes[0].effectiveTranscript, "welcome back to the show")
        XCTAssertGreaterThan(lines[0].takes[0].trimStart, 0.5)
        XCTAssertLessThanOrEqual(lines[0].takes[0].trimEnd, 4)
        XCTAssertGreaterThanOrEqual(lines[1].takes[0].trimStart, 4)
    }

    func testLaterRecordingWinsEvenWhenItsTimesAreEarlier() {
        let s1 = RecordingSession(audioFilename: "1.wav", sampleRate: 48000, duration: 60)
        let s2 = RecordingSession(audioFilename: "2.wav", sampleRate: 48000, duration: 5)
        let old = take(s1.id, 50, 54), redo = take(s2.id, 0, 4), silent = take(s2.id, 4, 5)
        let text = "welcome back to the show"
        var project = Project(chapters: [Chapter(title: "c", lines: [line(text, takes: [redo, old, silent])])], sessions: [s1, s2])
        LineRecording.polish(project: &project, sessionId: s1.id, asrSegments: [words(text, from: 51)])
        LineRecording.polish(project: &project, sessionId: s2.id, asrSegments: [words(text, from: 1)])
        LineRecording.finishPolish(in: &project)
        XCTAssertEqual(project.chapters[0].lines[0].takes.map(\.id), [old.id, redo.id, silent.id])
        XCTAssertEqual(project.chapters[0].lines[0].selectedTakeId, redo.id)
    }

    func testChosenAndHandCutTakesSurviveRealignment() {
        let session = UUID()
        let chosen = take(session, 0, 2, starred: true, recorded: false)
        let handCut = take(session, 5, 7, manual: true, recorded: false)
        let lines = [line("a b", takes: [chosen]), line("c d", takes: [handCut]), line("e f", takes: [take(session, 8, 9, recorded: false)])]
        var project = Project(chapters: [Chapter(title: "c", lines: lines)])
        let choices = UserTakeChoices(from: project)
        let rebuilt = [take(session, 0.1, 1.9, recorded: false), take(session, 5.2, 6.9, recorded: false), take(session, 8.1, 9, recorded: false)]
        for i in 0..<3 {
            project.chapters[0].lines[i].takes = [rebuilt[i]]
            project.chapters[0].lines[i].selectedTakeId = rebuilt[i].id
        }
        choices.restore(in: &project)
        XCTAssertEqual(project.chapters[0].lines.map(\.takes), [[chosen], [handCut], [rebuilt[2]]])
        XCTAssertEqual(project.chapters[0].lines.map(\.selectedTakeId), [chosen.id, handCut.id, rebuilt[2].id])
    }

    func testHandEditsApplyToTakesAlreadyCutByAI() {
        let segment = words("one two three four", from: 1)
        var take = Take(sessionId: UUID(), startTime: 0, endTime: 4, trimStart: 1, trimEnd: 2.55, words: segment.words)
        TimelineEditModel.materializeSpansIfNeeded(take: &take)
        let two = segment.words[1]
        TimelineEditModel.setMuted(true, wordId: two.id, take: &take)
        XCTAssertEqual(take.spans.map(\.startTime), [1, two.endTime])
        XCTAssertEqual(take.spans.map(\.endTime), [two.startTime, 2.55])
        TimelineEditModel.setMuted(false, wordId: two.id, take: &take)
        XCTAssertEqual(take.spans.count, 1)
        XCTAssertEqual(take.duration, 1.55, accuracy: 1e-9)
        TimelineEditModel.retrim(take: &take, start: 0.8, end: 2.0)
        XCTAssertEqual(take.effectiveSpans.map(\.startTime), [0.8])
        XCTAssertEqual(take.effectiveSpans.map(\.endTime), [2.0])
        XCTAssertTrue(take.isManuallyEdited)
    }

    func testSilenceTrimKeepsStumblesCut() {
        let session = RecordingSession(audioFilename: "a.wav", sampleRate: 48000, duration: 10)
        var cut = take(session.id, 0, 10)
        cut.spans = [AudioSpan(startTime: 1, endTime: 3), AudioSpan(startTime: 4, endTime: 8)]
        var project = Project(chapters: [Chapter(title: "c", lines: [line("a", takes: [cut])])], sessions: [session])
        ScriptAligner.applyQuickSilenceTrim(project: &project, sessionId: session.id, vadSegments: [SpeechSegment(start: 0.5, end: 7)])
        let spans = project.allLines[0].takes[0].spans
        XCTAssertEqual(spans.map(\.startTime), [1, 4])
        XCTAssertEqual(spans.map(\.endTime), [3, 7])
    }

    func testWholeLinesAreOnlyTrimmedAtTheirEnds() {
        let session = RecordingSession(audioFilename: "a.wav", sampleRate: 48000, duration: 10)
        var cut = take(session.id, 0, 10)
        cut.spans = [AudioSpan(startTime: 1, endTime: 3), AudioSpan(startTime: 4, endTime: 8)]
        cut.words = [("oh", 1.0, true), ("so", 1.5, false), ("um", 3.2, true), ("today", 4.5, false), ("bye", 7.5, true)].map {
            WordToken(text: $0.0, startTime: $0.1, endTime: $0.1 + 0.4, isMuted: $0.2)
        }
        let events = [
            RecordingEvent(sessionId: session.id, timestamp: 5, kind: .lookupMuteStart("so")),
            RecordingEvent(sessionId: session.id, timestamp: 6, kind: .lookupMuteEnd)
        ]
        var project = Project(keepsLinesWhole: true, chapters: [Chapter(title: "c", lines: [line("a", takes: [cut])])], sessions: [session], events: events)
        LineRecording.finishPolish(in: &project)
        var result = project.allLines[0].takes[0]
        // The false start and the trailing word go, the middle stays, except while a word was being looked up
        XCTAssertEqual(result.spans.first!.startTime, 1.4, accuracy: 1e-9)
        XCTAssertEqual(result.spans.last!.endTime, 7.5, accuracy: 1e-9)
        XCTAssertEqual(result.spans.count, 2)
        XCTAssertLessThanOrEqual(result.spans[0].endTime, 5)
        XCTAssertGreaterThan(result.spans[0].endTime, 4)
        XCTAssertEqual(result.words.map(\.text), ["so", "um", "today"])
        XCTAssertFalse(result.words.contains(where: \.isMuted))

        let whole = result.spans
        TimelineEditModel.materializeEditableSpans(in: &project)
        XCTAssertEqual(project.allLines[0].takes[0].spans.map(\.startTime), whole.map(\.startTime))

        project.events = []
        ScriptAligner.applyQuickSilenceTrim(project: &project, sessionId: session.id, vadSegments: [
            SpeechSegment(start: 2, end: 3), SpeechSegment(start: 4, end: 4.8), SpeechSegment(start: 6.5, end: 7)
        ])
        result = project.allLines[0].takes[0]
        XCTAssertEqual(result.spans.map(\.startTime), [2])
        XCTAssertEqual(result.spans.map(\.endTime), [7])
    }

    func testChangesMadeWhileAIRunsAreKept() {
        let session = UUID()
        let a1 = take(session, 0, 1), a2 = take(session, 1, 2), b1 = take(session, 3, 4)
        let snapshot = Project(chapters: [Chapter(title: "c", lines: [line("a", takes: [a1, a2]), line("b", takes: [b1])])])
        var ai = snapshot
        ai.chapters[0].lines[0].takes[1].trimStart = 1.2
        ai.chapters[0].lines[1].takes[0].trimStart = 3.2
        var now = snapshot
        now.polishSettings.interSentencePauseMs = 120
        now.chapters[0].lines[0].chooseTake(a1.id)
        XCTAssertTrue(UserTakeChoices.merge(aiResult: ai, startedFrom: snapshot, into: &now))
        XCTAssertEqual(now.polishSettings.interSentencePauseMs, 120)
        XCTAssertEqual(now.chapters[0].lines[0].selectedTakeId, a1.id)
        XCTAssertEqual(now.chapters[0].lines[1].takes[0].trimStart, 3.2)

        var edited = snapshot
        edited.rawScript = "new"
        let before = edited
        XCTAssertFalse(UserTakeChoices.merge(aiResult: ai, startedFrom: snapshot, into: &edited))
        XCTAssertEqual(edited, before)
    }

    func testFreeformAlignmentKeepsOtherRecordings() {
        let s1 = RecordingSession(audioFilename: "1.wav", sampleRate: 48000, duration: 5)
        let s2 = RecordingSession(audioFilename: "2.wav", sampleRate: 48000, duration: 5)
        var project = Project(mode: .freeform, chapters: [Chapter(title: "c", lines: [])], sessions: [s1, s2])
        for _ in 0..<2 {
            ScriptAligner.alignSession(project: &project, sessionId: s1.id, asrSegments: [words("good morning everyone", from: 1)])
            ScriptAligner.alignSession(project: &project, sessionId: s2.id, asrSegments: [words("see you next week", from: 1)])
        }
        XCTAssertEqual(project.allLines.map(\.text), ["good morning everyone", "see you next week"])
        XCTAssertEqual(project.allLines.map(\.takes.count), [1, 1])
    }
}
