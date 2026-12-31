import Accelerate
import Foundation

/// The part of a recording session made while one script line was on screen.
public struct LineSegment: Equatable, Sendable {
    public var lineId: UUID
    public var startTime: Double
    public var endTime: Double
    /// The user marked this pass as the one to use while recording it.
    public var isChosen: Bool
    /// Time actually spent speaking, so pausing to think doesn't look like reading on.
    public var speechDuration: Double

    public init(lineId: UUID, startTime: Double, endTime: Double, isChosen: Bool = false, speechDuration: Double? = nil) {
        self.lineId = lineId
        self.startTime = startTime
        self.endTime = endTime
        self.isChosen = isChosen
        self.speechDuration = speechDuration ?? max(0, endTime - startTime)
    }
}

/// Turns line-by-line recording passes into takes that can be played and exported without running AI.
public enum LineRecording {
    /// Builds a take from one pass, trimmed to its speech. Returns nil when the pass holds no speech.
    /// - Parameters:
    ///   - samples: audio of exactly `segment.startTime...segment.endTime`.
    ///   - excluded: session times that must not be used, e.g. while a word's pronunciation was played.
    public static func makeTake(
        segment: LineSegment,
        sessionId: UUID,
        samples: [Float],
        sampleRate: Double,
        transcript: String,
        excluded: [(Double, Double)] = []
    ) -> Take? {
        guard let speech = speechBounds(samples: samples, sampleRate: sampleRate) else { return nil }
        let spans = wholeSpans(
            from: segment.startTime + speech.start,
            to: min(segment.endTime, segment.startTime + speech.end),
            excluded: excluded
        )
        guard let first = spans.first, let last = spans.last else { return nil }
        return Take(
            sessionId: sessionId,
            startTime: segment.startTime,
            endTime: segment.endTime,
            trimStart: first.startTime,
            trimEnd: last.endTime,
            spans: spans,
            aiOriginalSpans: spans,
            transcript: transcript,
            isStarred: segment.isChosen,
            isLineRecorded: true
        )
    }

    /// Everything between two times except what must not be used.
    private static func wholeSpans(from start: Double, to end: Double, excluded: [(Double, Double)]) -> [AudioSpan] {
        var spans = [AudioSpan(startTime: start, endTime: end)]
        for (from, to) in excluded where to > from {
            spans = spans.flatMap { span -> [AudioSpan] in
                guard to > span.startTime, from < span.endTime else { return [span] }
                return [
                    AudioSpan(startTime: span.startTime, endTime: from),
                    AudioSpan(startTime: to, endTime: span.endTime)
                ].filter { $0.endTime - $0.startTime >= 0.1 }
            }
        }
        return spans
    }

    /// Undoes every cut between a take's first and last word, so pauses and small sounds stay as they were read.
    private static func makeWhole(_ take: inout Take, excluded: [(Double, Double)]) {
        guard var start = take.effectiveSpans.first?.startTime, var end = take.effectiveSpans.last?.endTime else { return }
        // A false start or repeat outside the kept words still goes
        let words = take.words.sorted { $0.startTime < $1.startTime }
        if let first = words.first(where: { !$0.isMuted }), let last = words.last(where: { !$0.isMuted }) {
            start = words.filter { $0.isMuted && $0.endTime <= first.startTime }.reduce(start) { max($0, $1.endTime) }
            end = words.filter { $0.isMuted && $0.startTime >= last.endTime }.reduce(end) { min($0, $1.startTime) }
        }
        let spans = wholeSpans(from: start, to: end, excluded: excluded)
        guard let first = spans.first, let last = spans.last else { return }
        take.spans = spans
        take.trimStart = first.startTime
        take.trimEnd = last.endTime
        take.aiOriginalSpans = spans // final: no later step may look for more to cut
        take.words = words.filter { $0.endTime > start && $0.startTime < end }.map { word in
            var word = word
            word.isMuted = false
            return word
        }
    }

    /// Speech range in seconds, padded, ignoring short bursts such as the key press that switched lines.
    static func speechBounds(samples: [Float], sampleRate: Double) -> (start: Double, end: Double)? {
        let runs = speechRuns(samples: samples, sampleRate: sampleRate)
        guard let first = runs.first, let last = runs.last else { return nil }
        let total = Double(samples.count) / sampleRate
        return (max(0, Double(first.start) * 0.01 - 0.12), min(total, Double(last.end) * 0.01 + 0.20))
    }

    public static func speechDuration(samples: [Float], sampleRate: Double) -> Double {
        speechRuns(samples: samples, sampleRate: sampleRate).reduce(0) { $0 + Double($1.end - $1.start) * 0.01 }
    }

    /// Stretches of speech, in 10 ms frames.
    private static func speechRuns(samples: [Float], sampleRate: Double) -> [(start: Int, end: Int)] {
        let frame = max(1, Int(sampleRate * 0.01))
        let count = samples.count / frame
        guard count >= 10 else { return [] }
        var rms = [Float](repeating: 0, count: count)
        samples.withUnsafeBufferPointer { buf in
            for i in 0..<count {
                vDSP_rmsqv(buf.baseAddress! + i * frame, 1, &rms[i], vDSP_Length(frame))
            }
        }
        // Capped so a pass that is nearly all speech does not mistake speech for the noise floor
        let floor = min(0.01, rms.sorted()[Int(Double(count) * 0.12)])
        let threshold = max(0.004, floor * 2.5)

        var runs: [(start: Int, end: Int)] = []
        for i in 0..<count where rms[i] >= threshold {
            if let last = runs.last, i - last.end <= 8 {
                runs[runs.count - 1].end = i + 1
            } else {
                runs.append((i, i + 1))
            }
        }
        runs.removeAll { $0.end - $0.start < 10 }
        return runs
    }

    /// True when the user read on without switching lines, so passes don't correspond to single lines
    /// and the session needs the full AI alignment instead.
    public static func isRunThrough(segments: [LineSegment], lines: [ScriptLine]) -> Bool {
        guard lines.count > 1 else { return false }
        let total = segments.reduce(0) { $0 + $1.speechDuration }
        guard total > 0 else { return false }
        let byId = Dictionary(lines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let overlong = segments.filter { seg in
            let tokens = byId[seg.lineId].map { BilingualText.tokenize($0.spokenText).count } ?? 0
            return seg.speechDuration > max(8, Double(tokens) * 0.62 * 3)
        }
        return overlong.reduce(0) { $0 + $1.speechDuration } > total * 0.5
    }

    /// Adds new takes to their lines. The latest take is used by default, but never displaces a chosen one
    /// unless `replacesChoice` is set (the user explicitly re-recorded that line).
    public static func attach(_ takes: [(lineId: UUID, take: Take)], to project: inout Project, replacesChoice: Bool = false) {
        for (lineId, take) in takes {
            project.updateLine(lineId) { line in
                let hadChoice = line.takes.contains(where: \.isStarred)
                let previous = line.selectedTake?.id
                line.takes.append(take)
                if take.isStarred {
                    line.chooseTake(take.id)
                } else if replacesChoice || !hadChoice {
                    line.selectTake(take.id)
                }
                // Warnings describe the take that was in use
                if line.selectedTake?.id != previous {
                    line.warnings = []
                    line.warningsDismissed = false
                }
            }
        }
    }

    /// Takes a session's takes back out, returning each line to the choice it had in `before`.
    public static func detach(sessionId: UUID, from project: inout Project, before: [ScriptLine]) {
        let old = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices
            where project.chapters[ci].lines[li].takes.contains(where: { $0.sessionId == sessionId }) {
                var line = project.chapters[ci].lines[li]
                line.takes.removeAll { $0.sessionId == sessionId }
                let previous = old[line.id]
                let chosen = previous?.takes.last(where: \.isStarred)?.id
                for ti in line.takes.indices { line.takes[ti].isStarred = line.takes[ti].id == chosen }
                line.selectedTakeId = previous?.selectedTakeId ?? line.takes.last?.id
                line.warnings = previous?.warnings ?? []
                project.chapters[ci].lines[li] = line
            }
        }
    }

    /// Times when the microphone was muted to play a word's pronunciation.
    public static func mutedIntervals(sessionId: UUID, events: [RecordingEvent]) -> [(Double, Double)] {
        ScriptAligner.buildExcludedIntervals(
            events: events.filter { $0.sessionId == sessionId }.sorted { $0.timestamp < $1.timestamp }
        ).filter { $0.1 > $0.0 }
    }

    private static func excludedBySession(in project: Project) -> [UUID: [(Double, Double)]] {
        Dictionary(project.sessions.map { ($0.id, mutedIntervals(sessionId: $0.id, events: project.events)) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: - AI finishing

    public static func isLineRecorded(sessionId: UUID, in project: Project) -> Bool {
        project.allLines.contains { $0.takes.contains { $0.isLineRecorded && $0.sessionId == sessionId } }
    }

    /// Cleans up each line-recorded take within its own pass: tightens the edges, cuts stumbles and records which
    /// words were heard. Never moves audio between lines, and leaves hand-edited takes alone.
    public static func polish(
        project: inout Project,
        sessionId: UUID,
        asrSegments: [ASRSegment],
        secondaryASRSegments: [ASRSegment]? = nil
    ) {
        guard let session = project.sessions.first(where: { $0.id == sessionId }) else { return }
        let events = project.events.filter { event in
            guard event.sessionId == sessionId else { return false }
            switch event.kind {
            case .lookupMuteStart, .lookupMuteEnd: return true
            default: return false
            }
        }
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                let line = project.chapters[ci].lines[li]
                for (ti, take) in line.takes.enumerated()
                where take.isLineRecorded && take.sessionId == sessionId && !take.isManuallyEdited {
                    let heard = clip(asrSegments, from: take.startTime, to: take.endTime)
                    let words = heard.flatMap(\.words)
                    guard !words.isEmpty else { continue }
                    var polished = take
                    polished.words = words
                    polished.transcript = BilingualText.joinTokensForDisplay(words.map(\.text))

                    let chapterId = UUID()
                    var mini = Project(
                        chapters: [Chapter(id: chapterId, title: "line", lines: [
                            ScriptLine(id: line.id, chapterId: chapterId, text: line.text, spokenText: line.spokenText)
                        ])],
                        sessions: [session],
                        events: events
                    )
                    ScriptAligner.alignSession(
                        project: &mini,
                        sessionId: sessionId,
                        asrSegments: heard,
                        secondaryASRSegments: secondaryASRSegments.map { clip($0, from: take.startTime, to: take.endTime) }
                    )
                    // Only trust the alignment for cutting when most of the line was recognised; otherwise keep the
                    // whole pass and let the recorded words raise a missing-words warning.
                    if let aligned = mini.chapters[0].lines.first(where: { $0.id == line.id })?.selectedTake {
                        let reference = BilingualText.tokenize(line.spokenText)
                        let covered = ScriptAligner.coveredRefIndices(of: aligned, refTokens: reference).count
                        if Double(covered) >= Double(reference.count) * 0.6 {
                            polished.trimStart = aligned.trimStart
                            polished.trimEnd = aligned.trimEnd
                            polished.spans = aligned.spans
                            polished.words = aligned.words
                            polished.transcript = aligned.transcript
                        }
                    }
                    project.chapters[ci].lines[li].takes[ti] = polished
                }
            }
        }
    }

    /// Last step for line-recorded takes: keeps them inside their own pass and picks the best take
    /// for lines where the user has not chosen one.
    public static func finishPolish(in project: inout Project) {
        let excluded = excludedBySession(in: project)
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                var line = project.chapters[ci].lines[li]
                guard line.takes.contains(where: \.isLineRecorded) else { continue }
                line.takes = project.inRecordingOrder(line.takes) // equally good takes: the later one wins
                for ti in line.takes.indices where line.takes[ti].isLineRecorded && !line.takes[ti].isManuallyEdited {
                    var take = line.takes[ti]
                    take.spans = take.effectiveSpans.compactMap { span in
                        var s = span
                        s.startTime = max(take.startTime, s.startTime)
                        s.endTime = min(take.endTime, s.endTime)
                        return s.endTime - s.startTime >= 0.06 ? s : nil
                    }
                    if take.spans.isEmpty {
                        take.spans = [AudioSpan(startTime: take.startTime, endTime: take.endTime)]
                    }
                    take.trimStart = take.spans[0].startTime
                    take.trimEnd = take.spans[take.spans.count - 1].endTime
                    take.aiOriginalSpans = nil // the editor's "AI version" is recorded from these final spans
                    if project.keepsLinesWhole { makeWhole(&take, excluded: excluded[take.sessionId] ?? []) }
                    line.takes[ti] = take
                }
                let isUserChoice = line.selectedTake.map { $0.isStarred || $0.isManuallyEdited } ?? false
                if !isUserChoice, line.takes.count > 1 {
                    line.selectedTakeId = ScriptAligner.chooseDefaultTakeId(for: line)
                    for ti in line.takes.indices {
                        line.takes[ti].isAIRecommended = line.takes[ti].id == line.selectedTakeId
                    }
                }
                project.chapters[ci].lines[li] = line
            }
        }
    }

    /// Trims line-recorded takes of one session to the given speech segments.
    static func trimToSpeech(project: inout Project, sessionId: UUID, speech: [SpeechSegment]) {
        let excluded = excludedBySession(in: project)[sessionId] ?? []
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                for ti in project.chapters[ci].lines[li].takes.indices {
                    var take = project.chapters[ci].lines[li].takes[ti]
                    guard take.isLineRecorded, take.sessionId == sessionId, !take.isManuallyEdited else { continue }
                    // Within the current spans, so stumbles that were already cut stay cut
                    let spans = take.effectiveSpans.flatMap { span in
                        speech.compactMap { seg -> AudioSpan? in
                            let start = max(span.startTime, seg.start), end = min(span.endTime, seg.end)
                            return end - start >= 0.1 ? AudioSpan(startTime: start, endTime: end) : nil
                        }
                    }
                    guard let first = spans.first, let last = spans.last else { continue }
                    take.spans = spans
                    take.aiOriginalSpans = spans
                    take.trimStart = first.startTime
                    take.trimEnd = last.endTime
                    if project.keepsLinesWhole { makeWhole(&take, excluded: excluded) }
                    project.chapters[ci].lines[li].takes[ti] = take
                }
            }
        }
    }

    private static func clip(_ segments: [ASRSegment], from start: Double, to end: Double) -> [ASRSegment] {
        segments.compactMap { seg in
            let words = seg.words.filter { ($0.startTime + $0.endTime) / 2 >= start && ($0.startTime + $0.endTime) / 2 <= end }
            guard let first = words.first, let last = words.last else { return nil }
            return ASRSegment(
                startTime: first.startTime,
                endTime: last.endTime,
                text: BilingualText.joinTokensForDisplay(words.map(\.text)),
                words: words
            )
        }
    }
}

/// The user's own decisions, captured before an AI run rebuilds takes and put back afterwards.
public struct UserTakeChoices: Sendable {
    private var takesByLine: [UUID: [Take]] = [:]
    private var chosenByLine: [UUID: UUID] = [:]
    private var manualLines: [(line: ScriptLine, afterLineId: UUID?)] = []

    public init(from project: Project) {
        for chapter in project.chapters {
            var previous: UUID?
            for line in chapter.lines {
                if line.isAdLib {
                    if line.takes.contains(where: \.isManuallyEdited) { manualLines.append((line, previous)) }
                    continue
                }
                previous = line.id
                // Unedited line-recorded takes are polished in place, so only the choice itself needs keeping
                takesByLine[line.id] = line.takes.filter { $0.isManuallyEdited || ($0.isStarred && !$0.isLineRecorded) }
                if let starred = line.takes.last(where: \.isStarred) {
                    chosenByLine[line.id] = starred.id
                } else if let selected = line.selectedTake, selected.isManuallyEdited {
                    chosenByLine[line.id] = selected.id
                }
            }
        }
    }

    /// Puts an AI result into the project as it is now, keeping whatever the user changed while AI was running.
    /// Returns false when the script changed meanwhile, so the result no longer fits.
    public static func merge(aiResult: Project, startedFrom snapshot: Project, into project: inout Project) -> Bool {
        guard project.rawScript == snapshot.rawScript,
              project.mode == .freeform || project.promptLines.map(\.id) == snapshot.promptLines.map(\.id) else { return false }
        var result = aiResult
        let before = Dictionary(snapshot.allLines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for line in project.allLines where before[line.id] != nil && before[line.id] != line {
            result.updateLine(line.id) { $0 = line }
        }
        if project.chapters != snapshot.chapters { UserTakeChoices(from: project).restore(in: &result) }
        project.chapters = result.chapters
        project.updatedAt = Date()
        return true
    }

    public func restore(in project: inout Project) {
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                var line = project.chapters[ci].lines[li]
                for kept in takesByLine[line.id] ?? [] {
                    line.takes.removeAll { other in
                        guard other.id != kept.id else { return true }
                        guard other.sessionId == kept.sessionId, !other.isManuallyEdited else { return false }
                        let overlap = min(other.trimEnd, kept.trimEnd) - max(other.trimStart, kept.trimStart)
                        return overlap > 0.5 * min(other.trimEnd - other.trimStart, kept.trimEnd - kept.trimStart)
                    }
                    line.takes.append(kept)
                }
                if let chosen = chosenByLine[line.id], let take = line.takes.first(where: { $0.id == chosen }) {
                    if take.isStarred { line.chooseTake(chosen) } else { line.selectedTakeId = chosen }
                }
                // Realigning puts rebuilt takes anywhere; keep "take 2" meaning the second one recorded
                line.takes = project.inRecordingOrder(line.takes)
                project.chapters[ci].lines[li] = line
            }
            for (line, afterId) in manualLines
            where line.chapterId == project.chapters[ci].id && !project.chapters[ci].lines.contains(where: { $0.id == line.id }) {
                let index = afterId.flatMap { id in project.chapters[ci].lines.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
                project.chapters[ci].lines.insert(line, at: index)
            }
        }
    }
}
