import Accelerate
import Foundation

/// A single highlighted WYSIWYG clip belonging to a chapter/line/take/span.
public struct EditableClipRef: Identifiable, Equatable, Sendable {
    public var id: UUID { spanId }
    public var chapterId: UUID
    public var lineId: UUID
    public var takeId: UUID
    public var spanId: UUID
    public var sessionId: UUID
    public var startTime: Double
    public var endTime: Double
    public var pauseAfterMs: Int
    public var lineText: String
    public var isManualAdLib: Bool
    public var hasWarning: Bool
    public var canResetToAI: Bool

    public init(
        chapterId: UUID,
        lineId: UUID,
        takeId: UUID,
        spanId: UUID,
        sessionId: UUID,
        startTime: Double,
        endTime: Double,
        pauseAfterMs: Int,
        lineText: String,
        isManualAdLib: Bool,
        hasWarning: Bool,
        canResetToAI: Bool
    ) {
        self.chapterId = chapterId
        self.lineId = lineId
        self.takeId = takeId
        self.spanId = spanId
        self.sessionId = sessionId
        self.startTime = startTime
        self.endTime = max(startTime, endTime)
        self.pauseAfterMs = pauseAfterMs
        self.lineText = lineText
        self.isManualAdLib = isManualAdLib
        self.hasWarning = hasWarning
        self.canResetToAI = canResetToAI
    }

    public var duration: Double { max(0, endTime - startTime) }
}

/// A comfortable ~15–35s paragraph window inside a chapter's raw waveform for zero-scroll fine-tuning.
public struct WaveformParagraph: Identifiable, Equatable, Sendable {
    public var id: String
    public var index: Int
    public var chapterId: UUID
    public var sessionId: UUID
    public var startTime: Double
    public var endTime: Double
    public var lineIds: [UUID]
    public var clips: [EditableClipRef]
    public var warnings: [EditWarning]

    public init(
        id: String,
        index: Int,
        chapterId: UUID,
        sessionId: UUID,
        startTime: Double,
        endTime: Double,
        lineIds: [UUID],
        clips: [EditableClipRef],
        warnings: [EditWarning]
    ) {
        self.id = id
        self.index = index
        self.chapterId = chapterId
        self.sessionId = sessionId
        self.startTime = startTime
        self.endTime = max(startTime + 0.1, endTime)
        self.lineIds = lineIds
        self.clips = clips
        self.warnings = warnings
    }

    public var duration: Double { max(0.1, endTime - startTime) }
}

public enum TimelineEditModel {
    // MARK: - 1. Materialize WYSIWYG Editable Spans

    /// Converts AI internal muted-word cutouts into explicit disconnected `AudioSpan` blocks so that
    /// highlighted regions on the raw waveform match 100% of what plays and exports.
    public static func materializeEditableSpans(
        in project: inout Project,
        sessionURLProvider: ((RecordingSession) -> URL)? = nil
    ) {
        var envBySession: [UUID: AcousticEnvelope] = [:]
        var audioBySession: [UUID: AudioBufferData] = [:]
        if let provider = sessionURLProvider {
            for session in project.sessions {
                let url = provider(session)
                if let buf = try? AudioDSP.readMonoFloatSamples(from: url), !buf.samples.isEmpty {
                    audioBySession[session.id] = buf
                    envBySession[session.id] = AcousticEnvelope.compute(samples: buf.samples, sampleRate: buf.sampleRate, frameDuration: 0.01)
                }
            }
        }

        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                let selId = project.chapters[ci].lines[li].selectedTake?.id
                guard let selId,
                      let ti = project.chapters[ci].lines[li].takes.firstIndex(where: { $0.id == selId }) else {
                    continue
                }
                var take = project.chapters[ci].lines[li].takes[ti]
                guard !take.isManuallyEdited else { continue }
                let env = envBySession[take.sessionId]
                let isFresh = take.aiOriginalSpans == nil
                materializeSpansIfNeeded(take: &take, envelope: env)
                if isFresh, let audio = audioBySession[take.sessionId] {
                    splitSpansAtHiddenCuts(take: &take, audio: audio)
                }
                project.chapters[ci].lines[li].takes[ti] = take
            }
        }
    }

    /// Turns stumbles and long silences inside spans into visible cuts, so the editor, playback and export all agree.
    private static func splitSpansAtHiddenCuts(take: inout Take, audio: AudioBufferData) {
        var result: [AudioSpan] = []
        for span in take.spans {
            let ranges = AudioDSP.cleanSpanRanges(
                spanStart: span.startTime,
                spanEnd: span.endTime,
                words: take.words,
                sessionSamples: audio.samples,
                sampleRate: audio.sampleRate
            ).filter { Double($0.count) / audio.sampleRate >= 0.06 }
            guard ranges.count > 1 || (ranges.count == 1 && Double(ranges[0].count) / audio.sampleRate < span.duration - 0.02) else {
                result.append(span)
                continue
            }
            for (i, r) in ranges.enumerated() {
                result.append(AudioSpan(
                    startTime: Double(r.lowerBound) / audio.sampleRate,
                    endTime: Double(r.upperBound) / audio.sampleRate,
                    pauseAfterMs: i == ranges.count - 1 ? span.pauseAfterMs : 0
                ))
            }
        }
        guard let first = result.first, let last = result.last else { return }
        take.spans = result
        take.aiOriginalSpans = result
        take.trimStart = first.startTime
        take.trimEnd = last.endTime
    }

    /// Ensures a single `Take` has explicit WYSIWYG `spans` and a snapshot in `aiOriginalSpans`.
    /// Moves the outer edges of a take by hand.
    public static func retrim(take: inout Take, start: Double, end: Double) {
        guard end - start >= 0.05 else { return }
        materializeSpansIfNeeded(take: &take)
        var spans = take.spans.filter { $0.endTime > start + 0.02 && $0.startTime < end - 0.02 }
        if spans.isEmpty { spans = [AudioSpan(startTime: start, endTime: end)] }
        spans[0].startTime = start
        spans[spans.count - 1].endTime = end
        applyManual(spans, to: &take)
    }

    /// Cuts a word out of a take, or brings it back.
    public static func setMuted(_ muted: Bool, wordId: UUID, take: inout Take) {
        guard let wi = take.words.firstIndex(where: { $0.id == wordId }) else { return }
        materializeSpansIfNeeded(take: &take)
        take.words[wi].isMuted = muted
        let start = take.words[wi].startTime, end = take.words[wi].endTime
        guard end > start else { return }
        var spans: [AudioSpan] = []
        if muted {
            for span in take.spans {
                guard end > span.startTime, start < span.endTime else { spans.append(span); continue }
                var left = span, right = span
                left.endTime = start
                left.pauseAfterMs = 0
                right.startTime = end
                if left.endTime - left.startTime >= 0.03 {
                    right.id = UUID()
                    spans.append(left)
                }
                if right.endTime - right.startTime >= 0.03 { spans.append(right) }
            }
            // Never cut the last thing left: the take would have no audio
            if spans.isEmpty { take.words[wi].isMuted = false; return }
        } else {
            spans = take.spans
            if let i = spans.firstIndex(where: { start <= $0.endTime + 0.08 && end >= $0.startTime - 0.08 }) {
                spans[i].startTime = min(spans[i].startTime, start)
                spans[i].endTime = max(spans[i].endTime, end)
                if i + 1 < spans.count, spans[i + 1].startTime > spans[i].startTime, spans[i + 1].startTime - spans[i].endTime <= 0.08 {
                    spans[i].endTime = max(spans[i].endTime, spans[i + 1].endTime)
                    spans[i].pauseAfterMs = spans[i + 1].pauseAfterMs
                    spans.remove(at: i + 1)
                }
            } else {
                let i = spans.firstIndex { $0.startTime > start } ?? spans.count
                spans.insert(AudioSpan(startTime: start, endTime: end), at: i)
            }
        }
        applyManual(spans, to: &take)
    }

    private static func applyManual(_ spans: [AudioSpan], to take: inout Take) {
        take.spans = spans
        take.trimStart = spans.first?.startTime ?? take.trimStart
        take.trimEnd = spans.last?.endTime ?? take.trimEnd
        take.isManuallyEdited = true
        take.hardMaxEnd = nil
    }

    public static func materializeSpansIfNeeded(take: inout Take, envelope: AcousticEnvelope? = nil) {
        if !take.spans.isEmpty && take.aiOriginalSpans != nil {
            return
        }

        let baseSpans = take.effectiveSpans
        guard !baseSpans.isEmpty else { return }

        let mutedWords = take.words.filter(\.isMuted).sorted { $0.startTime < $1.startTime }
        var result: [AudioSpan] = []

        if mutedWords.isEmpty {
            result = baseSpans.enumerated().map { idx, sp in
                AudioSpan(
                    id: sp.id,
                    startTime: sp.startTime,
                    endTime: sp.endTime,
                    pauseAfterMs: idx < baseSpans.count - 1 ? sp.pauseAfterMs : 0
                )
            }
        } else {
            for (bIdx, base) in baseSpans.enumerated() {
                var excised: [(Double, Double)] = []
                for w in mutedWords {
                    let s = max(base.startTime, w.startTime)
                    let e = min(base.endTime, w.endTime)
                    guard e > s + 0.01 else { continue }
                    let snappedS: Double
                    let snappedE: Double
                    if let env = envelope {
                        snappedS = snapTimeToQuietValley(time: s, envelope: env, minBound: base.startTime, maxBound: min(e, s + 0.045), radiusSec: 0.03)
                        snappedE = snapTimeToQuietValley(time: e, envelope: env, minBound: max(snappedS, e - 0.045), maxBound: base.endTime, radiusSec: 0.03)
                    } else {
                        snappedS = s
                        snappedE = e
                    }
                    if snappedE > snappedS + 0.02 {
                        excised.append((snappedS, snappedE))
                    }
                }
                excised.sort { $0.0 < $1.0 }
                // Merge overlapping or micro-separated (< 60ms) excised intervals
                var merged: [(Double, Double)] = []
                for iv in excised {
                    if let last = merged.last, iv.0 <= last.1 + 0.06 {
                        merged[merged.count - 1].1 = max(last.1, iv.1)
                    } else {
                        merged.append(iv)
                    }
                }

                var cursor = base.startTime
                var subSpans: [AudioSpan] = []
                for (ms, me) in merged {
                    if ms - cursor >= 0.06 {
                        subSpans.append(AudioSpan(startTime: cursor, endTime: ms, pauseAfterMs: 0))
                    }
                    cursor = max(cursor, me)
                }
                if base.endTime - cursor >= 0.06 {
                    let tailPause = (bIdx < baseSpans.count - 1) ? base.pauseAfterMs : 0
                    subSpans.append(AudioSpan(startTime: cursor, endTime: base.endTime, pauseAfterMs: tailPause))
                } else if !subSpans.isEmpty {
                    subSpans[subSpans.count - 1].pauseAfterMs = (bIdx < baseSpans.count - 1) ? base.pauseAfterMs : 0
                }
                if subSpans.isEmpty {
                    result.append(AudioSpan(startTime: base.startTime, endTime: base.endTime, pauseAfterMs: bIdx < baseSpans.count - 1 ? base.pauseAfterMs : 0))
                } else {
                    result.append(contentsOf: subSpans)
                }
            }
        }

        if let lastIdx = result.indices.last {
            result[lastIdx].pauseAfterMs = 0
        }
        take.spans = result
        take.aiOriginalSpans = result
        take.trimStart = result.first?.startTime ?? take.trimStart
        take.trimEnd = result.last?.endTime ?? take.trimEnd
        // Clear mute flags because excluded intervals are now explicitly removed between spans
        // (avoids double-cutting when AudioDSP renders the take).
        for wi in take.words.indices {
            take.words[wi].isMuted = false
        }
    }

    // MARK: - 2. Automatic AI Suspicion Warning Analyzer

    public static func analyzeProjectWarnings(
        _ project: inout Project,
        envelopes precomputedEnvelopes: [UUID: AcousticEnvelope]? = nil,
        sessionURLProvider: ((RecordingSession) -> URL)? = nil
    ) {
        var envelopes = precomputedEnvelopes ?? [:]
        if let provider = sessionURLProvider {
            for session in project.sessions where envelopes[session.id] == nil {
                let url = provider(session)
                if let buf = try? AudioDSP.readMonoFloatSamples(from: url), !buf.samples.isEmpty {
                    envelopes[session.id] = AcousticEnvelope.compute(samples: buf.samples, sampleRate: buf.sampleRate, frameDuration: 0.01)
                }
            }
        }

        // Gather all selected span bounds per session so touching neighbor lines are not false-flagged
        var selectedBoundsBySession: [UUID: [(start: Double, end: Double, lineId: UUID)]] = [:]
        for ch in project.chapters {
            for line in ch.lines where !line.isNoteOnly && !line.isExcluded && !line.isAdLib {
                guard let take = line.selectedTake else { continue }
                for sp in take.effectiveSpans {
                    selectedBoundsBySession[take.sessionId, default: []].append((sp.startTime, sp.endTime, line.id))
                }
            }
        }

        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                var line = project.chapters[ci].lines[li]
                line.warnings = []
                guard !line.isNoteOnly && !line.isAdLib else {
                    project.chapters[ci].lines[li] = line
                    continue
                }

                guard let take = line.selectedTake else {
                    line.warnings.append(EditWarning(
                        kind: .missingWords,
                        severity: .high,
                        message: "未匹配到录音，可在波形暗区框选片段或点击补录"
                    ))
                    project.chapters[ci].lines[li] = line
                    continue
                }

                let spans = take.effectiveSpans
                let firstStart = spans.first?.startTime ?? take.trimStart
                let lastEnd = spans.last?.endTime ?? take.trimEnd

                // 1. Missing / unmatched script words (especially CJK or edge words)
                let refTokens = BilingualText.tokenize(line.spokenText)
                if !refTokens.isEmpty && !take.words.isEmpty && !take.isManuallyEdited {
                    let covered = ScriptAligner.coveredRefIndices(of: take, refTokens: refTokens)
                    let missingIndices = refTokens.indices.filter { !covered.contains($0) }
                    let missingCJK = missingIndices.filter { BilingualText.containsCJK(refTokens[$0]) }
                    let missingEdge = !covered.contains(0) || !covered.contains(refTokens.count - 1)
                    if !missingCJK.isEmpty || missingIndices.count >= 2 || missingEdge {
                        let preview = missingIndices.prefix(4).map { refTokens[$0] }.joined(separator: " ")
                        let suffix = missingIndices.count > 4 ? "…" : ""
                        let edgeTime = (!covered.contains(0)) ? firstStart : lastEnd
                        line.warnings.append(EditWarning(
                            kind: .missingWords,
                            severity: .high,
                            message: "疑似漏词：\(preview)\(suffix)",
                            timestamp: edgeTime
                        ))
                    }
                }

                // 2. Tight cut edges / potential consonant or tail clipping
                if let env = envelopes[take.sessionId], env.frameCount > 0 {
                    let neighborBounds = selectedBoundsBySession[take.sessionId] ?? []
                    let hitPrev = neighborBounds.contains { $0.lineId != line.id && abs(firstStart - $0.end) <= 0.08 && $0.start < firstStart }
                    let hitNext = neighborBounds.contains { $0.lineId != line.id && abs($0.start - lastEnd) <= 0.08 && $0.end > lastEnd }

                    let preRMS = meanRMS(env: env, start: max(0, firstStart - 0.09), end: max(0, firstStart - 0.02))
                    if !hitPrev && preRMS >= env.speechActiveRMS * 1.45 {
                        line.warnings.append(EditWarning(
                            kind: .tightEdge,
                            severity: .high,
                            message: "左边界可能偏紧，建议试听开头是否丢声母",
                            timestamp: firstStart
                        ))
                    }

                    let postRMS = meanRMS(env: env, start: lastEnd + 0.02, end: min(env.duration, lastEnd + 0.11))
                    let sliceMean = max(1e-5, meanRMS(env: env, start: firstStart, end: lastEnd))
                    let tailRMS = meanRMS(env: env, start: max(firstStart, lastEnd - 0.04), end: lastEnd)
                    let hardTight = take.hardMaxEnd.map { abs(lastEnd - $0) <= 0.04 } ?? false
                    let isCliff = (tailRMS / sliceMean >= 0.45 && tailRMS >= env.speechActiveRMS)

                    if (!hitNext && postRMS >= env.speechActiveRMS * 1.45) || isCliff || hardTight {
                        line.warnings.append(EditWarning(
                            kind: .tightEdge,
                            severity: .high,
                            message: hardTight ? "右边界紧贴后续人声，建议试听结尾是否自然" : "右边界可能偏紧或截断，建议试听结尾",
                            timestamp: lastEnd
                        ))
                    }
                }

                // 3. Internal split edits or heavy retake count
                if spans.count >= 2 && !take.isManuallyEdited {
                    line.warnings.append(EditWarning(
                        kind: .internalEdit,
                        severity: .medium,
                        message: "AI 在句内剔除了口误/停顿并拆成 \(spans.count) 段，建议试听拼接处",
                        timestamp: spans[0].endTime
                    ))
                } else if line.takes.count >= 4 {
                    line.warnings.append(EditWarning(
                        kind: .internalEdit,
                        severity: .medium,
                        message: "本句录制了 \(line.takes.count) 遍，建议确认已选为最满意版本",
                        timestamp: firstStart
                    ))
                }

                // 4. Audio quality issues (clipping or low SNR)
                if let q = take.qualityDetails {
                    if q.hasClipping {
                        line.warnings.append(EditWarning(
                            kind: .audioQuality,
                            severity: .medium,
                            message: "本句存在轻微削波爆音",
                            timestamp: firstStart
                        ))
                    } else if q.snrDB < 10.0 {
                        line.warnings.append(EditWarning(
                            kind: .audioQuality,
                            severity: .medium,
                            message: String(format: "本句信噪比偏低（%.0f dB，底噪较大）", q.snrDB),
                            timestamp: firstStart
                        ))
                    }
                }

                project.chapters[ci].lines[li] = line
            }
        }
    }

    // MARK: - 3. Smart Two-Layer Paragraph Chunker (章节 → 段落)

    /// Splits a chapter's raw recording along script line boundaries + long silences (>= 1.2s)
    /// into comfortable ~15–35s paragraph cards so users rarely need horizontal scrolling.
    public static func buildChapterParagraphs(
        chapter: Chapter,
        chapterIndex: Int,
        allChapters: [Chapter],
        sessions: [RecordingSession],
        envelopes: [UUID: AcousticEnvelope] = [:],
        targetParagraphSec: Double = 24.0,
        maxParagraphSec: Double = 38.0,
        preferredSilenceSec: Double = 1.2
    ) -> [WaveformParagraph] {
        guard !sessions.isEmpty else { return [] }
        let sessionMap = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })

        // Collect all selected WYSIWYG clips belonging to this chapter (grouped by sessionId)
        var clipsBySession: [UUID: [EditableClipRef]] = [:]
        var linesBySession: [UUID: [ScriptLine]] = [:]
        var unmatchedLines: [ScriptLine] = []

        for line in chapter.lines where !line.isNoteOnly {
            guard let take = line.selectedTake, !line.isExcluded else {
                if !line.isAdLib && !line.isExcluded {
                    unmatchedLines.append(line)
                }
                continue
            }
            linesBySession[take.sessionId, default: []].append(line)
            let spans = take.effectiveSpans
            let hasWarn = !line.activeWarnings.isEmpty
            let canReset = (take.aiOriginalSpans != nil && (take.isManuallyEdited || take.spans != take.aiOriginalSpans))
            for (sIdx, sp) in spans.enumerated() {
                let pauseAfter: Int
                if sIdx < spans.count - 1 {
                    pauseAfter = sp.pauseAfterMs
                } else {
                    pauseAfter = line.customPauseAfterMs ?? -1 // -1 signals "use project default"
                }
                clipsBySession[take.sessionId, default: []].append(EditableClipRef(
                    chapterId: chapter.id,
                    lineId: line.id,
                    takeId: take.id,
                    spanId: sp.id,
                    sessionId: take.sessionId,
                    startTime: sp.startTime,
                    endTime: sp.endTime,
                    pauseAfterMs: pauseAfter,
                    lineText: line.text,
                    isManualAdLib: line.isAdLib,
                    hasWarning: hasWarn,
                    canResetToAI: canReset
                ))
            }
        }

        // Order sessions chronologically by project.sessions order
        let activeSessions = sessions.filter { clipsBySession[$0.id] != nil || (sessions.count == 1 && chapterIndex == 0 && !unmatchedLines.isEmpty) }
        if activeSessions.isEmpty {
            // Fallback: if this chapter has no matched clips yet, attach the primary session's silent-chunked window
            guard let primary = sessions.first else { return [] }
            let totalDur = max(1.0, primary.duration)
            let chunkLen = min(30.0, totalDur)
            var out: [WaveformParagraph] = []
            var t = 0.0
            var idx = 0
            while t < totalDur - 0.1 {
                let end = min(totalDur, t + chunkLen)
                out.append(WaveformParagraph(
                    id: "\(chapter.id.uuidString)-s\(primary.id.uuidString)-p\(idx)",
                    index: idx,
                    chapterId: chapter.id,
                    sessionId: primary.id,
                    startTime: t,
                    endTime: end,
                    lineIds: idx == 0 ? unmatchedLines.map(\.id) : [],
                    clips: [],
                    warnings: idx == 0 ? unmatchedLines.flatMap(\.activeWarnings) : []
                ))
                t = end
                idx += 1
                if idx >= 8 { break } // Avoid flooding empty chapter with huge session
            }
            return out
        }

        // Compute neighbor chapter bounds per session so padding never steals another chapter's speech
        var prevChEndBySession: [UUID: Double] = [:]
        var nextChStartBySession: [UUID: Double] = [:]
        if chapterIndex > 0 {
            for l in allChapters[chapterIndex - 1].lines {
                if let t = l.selectedTake {
                    prevChEndBySession[t.sessionId] = max(prevChEndBySession[t.sessionId] ?? 0, t.trimEnd)
                }
            }
        }
        if chapterIndex + 1 < allChapters.count {
            for l in allChapters[chapterIndex + 1].lines {
                if let t = l.selectedTake {
                    let cur = nextChStartBySession[t.sessionId] ?? Double.greatestFiniteMagnitude
                    nextChStartBySession[t.sessionId] = min(cur, t.trimStart)
                }
            }
        }

        var paragraphs: [WaveformParagraph] = []
        var globalIdx = 0
        var assignedUnmatched = false

        for session in activeSessions {
            guard let sessionInfo = sessionMap[session.id] else { continue }
            let sessionDur = max(1.0, sessionInfo.duration > 0 ? sessionInfo.duration : ((clipsBySession[session.id]?.map(\.endTime).max() ?? 10.0) + 1.5))
            let env = envelopes[session.id]
            let allClips = (clipsBySession[session.id] ?? []).sorted { $0.startTime < $1.startTime }
            let sessionLines = (linesBySession[session.id] ?? []).sorted {
                ($0.selectedTake?.trimStart ?? 0) < ($1.selectedTake?.trimStart ?? 0)
            }

            guard !sessionLines.isEmpty else { continue }

            let minAllowed = prevChEndBySession[session.id].map { $0 + 0.05 } ?? 0.0
            let maxAllowed = nextChStartBySession[session.id].map { max(minAllowed + 0.5, $0 - 0.05) } ?? sessionDur

            // Group lines chronologically into comfortable paragraphs
            var groups: [[ScriptLine]] = []
            var curGroup: [ScriptLine] = []
            for line in sessionLines {
                if curGroup.isEmpty {
                    curGroup.append(line)
                    continue
                }
                let prevLine = curGroup.last!
                let groupStart = curGroup.first?.selectedTake?.trimStart ?? 0
                let prevEnd = prevLine.selectedTake?.trimEnd ?? groupStart
                let curStart = line.selectedTake?.trimStart ?? prevEnd
                let curEnd = line.selectedTake?.trimEnd ?? curStart
                let gap = max(0, curStart - prevEnd)
                let projectedDur = curEnd - groupStart

                let shouldBreak = (projectedDur > maxParagraphSec)
                    || (curGroup.count >= 4)
                    || (projectedDur >= targetParagraphSec && gap >= preferredSilenceSec)
                    || (gap >= 3.2 && curGroup.count >= 1)

                if shouldBreak {
                    groups.append(curGroup)
                    curGroup = [line]
                } else {
                    curGroup.append(line)
                }
            }
            if !curGroup.isEmpty { groups.append(curGroup) }

            for (gi, grp) in groups.enumerated() {
                let firstStart = grp.compactMap { $0.selectedTake?.effectiveSpans.first?.startTime ?? $0.selectedTake?.trimStart }.min() ?? 0
                let lastEnd = grp.compactMap { $0.selectedTake?.effectiveSpans.last?.endTime ?? $0.selectedTake?.trimEnd }.max() ?? (firstStart + 1.0)

                let prevGrpEnd = (gi > 0) ? (groups[gi - 1].compactMap { $0.selectedTake?.trimEnd }.max() ?? 0) : minAllowed
                let nextGrpStart = (gi + 1 < groups.count) ? (groups[gi + 1].compactMap { $0.selectedTake?.trimStart }.min() ?? maxAllowed) : maxAllowed

                let leftGap = max(0, firstStart - prevGrpEnd)
                let rightGap = max(0, nextGrpStart - lastEnd)

                let pStart: Double
                if gi == 0 {
                    pStart = max(minAllowed, max(0, firstStart - min(1.5, max(0.35, leftGap * 0.5))))
                } else {
                    pStart = max(prevGrpEnd + 0.02, firstStart - min(1.8, leftGap * 0.5))
                }
                let pEnd: Double
                if gi == groups.count - 1 {
                    pEnd = min(sessionDur, min(maxAllowed, lastEnd + min(1.8, max(0.45, rightGap * 0.5))))
                } else {
                    pEnd = min(nextGrpStart - 0.02, lastEnd + min(1.8, rightGap * 0.5))
                }

                // If a single long group still spans > 42s with a deep silence valley, split it cleanly into sub-windows
                let subWindows = splitOversizedWindow(
                    start: pStart,
                    end: max(pStart + 0.5, pEnd),
                    clips: allClips.filter { $0.endTime > pStart && $0.startTime < pEnd },
                    envelope: env,
                    maxWindowSec: 42.0
                )

                var grpLineIds = grp.map(\.id)
                var grpWarnings = grp.flatMap(\.activeWarnings)
                if !assignedUnmatched && !unmatchedLines.isEmpty {
                    // Place unmatched lines in the chronologically closest paragraph (first paragraph for now)
                    assignedUnmatched = true
                    grpLineIds.append(contentsOf: unmatchedLines.map(\.id))
                    grpWarnings.append(contentsOf: unmatchedLines.flatMap(\.activeWarnings))
                }

                for (swIdx, win) in subWindows.enumerated() {
                    let winClips = allClips.filter { $0.endTime > win.start && $0.startTime < win.end }
                    let winLineIds = (swIdx == 0) ? grpLineIds : Array(Set(winClips.map(\.lineId)))
                    let winWarnings = (swIdx == 0) ? grpWarnings : grpWarnings.filter { w in
                        guard let ts = w.timestamp else { return false }
                        return ts >= win.start && ts <= win.end
                    }
                    paragraphs.append(WaveformParagraph(
                        id: "\(chapter.id.uuidString)-s\(session.id.uuidString)-p\(globalIdx)",
                        index: globalIdx,
                        chapterId: chapter.id,
                        sessionId: session.id,
                        startTime: win.start,
                        endTime: win.end,
                        lineIds: winLineIds,
                        clips: winClips,
                        warnings: winWarnings
                    ))
                    globalIdx += 1
                }
            }
        }

        // Re-recorded lines live in later sessions; show paragraphs in script order rather than recording order.
        let order = Dictionary(chapter.lines.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        func position(_ p: WaveformParagraph) -> Int { p.clips.compactMap { order[$0.lineId] }.min() ?? Int.max }
        return paragraphs.enumerated()
            .sorted { (position($0.element), $0.offset) < (position($1.element), $1.offset) }
            .enumerated()
            .map { index, item in
                var p = item.element
                p.index = index
                return p
            }
    }

    /// Manual-cutting view: covers the source recordings end to end in fixed windows, whether or not they hold clips.
    /// Recordings whose original filename names a different chapter are left out unless this chapter already uses them.
    public static func buildFullRawParagraphs(
        chapter: Chapter,
        allChapters: [Chapter],
        sessions: [RecordingSession],
        focusedLineId: UUID? = nil,
        windowSec: Double = 30.0
    ) -> [WaveformParagraph] {
        var clipsBySession: [UUID: [EditableClipRef]] = [:]
        for line in chapter.lines where !line.isNoteOnly && !line.isExcluded {
            guard let take = line.selectedTake else { continue }
            let spans = take.effectiveSpans
            for (i, sp) in spans.enumerated() {
                clipsBySession[take.sessionId, default: []].append(EditableClipRef(
                    chapterId: chapter.id,
                    lineId: line.id,
                    takeId: take.id,
                    spanId: sp.id,
                    sessionId: take.sessionId,
                    startTime: sp.startTime,
                    endTime: sp.endTime,
                    pauseAfterMs: i < spans.count - 1 ? sp.pauseAfterMs : (line.customPauseAfterMs ?? -1),
                    lineText: line.text,
                    isManualAdLib: line.isAdLib,
                    hasWarning: !line.activeWarnings.isEmpty,
                    canResetToAI: take.aiOriginalSpans != nil && (take.isManuallyEdited || take.spans != take.aiOriginalSpans)
                ))
            }
        }

        let unmatched = chapter.lines.filter { !$0.isNoteOnly && !$0.isAdLib && !$0.isExcluded && $0.selectedTake == nil }
        // The line the next box selection will be attached to; repeated on every window so it stays visible.
        let nextLine = unmatched.first { $0.id == focusedLineId } ?? unmatched.first
        let linesById = Dictionary(chapter.lines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        var out: [WaveformParagraph] = []
        for session in sessions {
            let clips = (clipsBySession[session.id] ?? []).sorted { $0.startTime < $1.startTime }
            if clips.isEmpty,
               let owner = chapterMatching(sourceFilename: session.sourceFilename, in: allChapters),
               owner.id != chapter.id {
                continue
            }

            let total = max(session.duration, clips.map(\.endTime).max() ?? 0)
            var start = 0.0
            while start < total - 0.05 {
                var end = start + windowSec
                // Never cut through a clip, and avoid leaving a tiny trailing window.
                while let crossing = clips.first(where: { $0.startTime < end && $0.endTime > end }) {
                    end = crossing.endTime
                }
                if total - end < 5.0 { end = total }

                let windowClips = clips.filter { $0.startTime >= start && $0.startTime < end }
                var lineIds: [UUID] = []
                let extra = out.isEmpty ? unmatched.map(\.id) : [nextLine?.id].compactMap { $0 }
                for id in windowClips.map(\.lineId) + extra where !lineIds.contains(id) {
                    lineIds.append(id)
                }
                let warningLineIds = Set(windowClips.map(\.lineId))
                    .union(out.isEmpty ? unmatched.map(\.id) : [])
                out.append(WaveformParagraph(
                    id: "\(chapter.id.uuidString)-s\(session.id.uuidString)-raw\(Int(start * 1000))",
                    index: out.count,
                    chapterId: chapter.id,
                    sessionId: session.id,
                    startTime: start,
                    endTime: end,
                    lineIds: lineIds,
                    clips: windowClips,
                    warnings: lineIds.filter(warningLineIds.contains).flatMap { linesById[$0]?.activeWarnings ?? [] }
                ))
                start = end
            }
        }
        return out
    }

    /// When a line's selected take comes from a recording named after another chapter, switches to the best take
    /// from this chapter's own recording if there is one. Starred takes are the user's choice and stay selected.
    public static func preferChapterRecordings(in project: inout Project) {
        var ownerBySession: [UUID: UUID] = [:]
        for session in project.sessions {
            ownerBySession[session.id] = chapterMatching(sourceFilename: session.sourceFilename, in: project.chapters)?.id
        }
        guard !ownerBySession.isEmpty else { return }
        for ci in project.chapters.indices {
            let chapterId = project.chapters[ci].id
            for li in project.chapters[ci].lines.indices {
                let line = project.chapters[ci].lines[li]
                guard let selected = line.selectedTake, !selected.isStarred,
                      let owner = ownerBySession[selected.sessionId], owner != chapterId,
                      let own = line.takes
                          .filter({ ownerBySession[$0.sessionId] == chapterId })
                          .max(by: { ($0.qualityScore ?? 0) < ($1.qualityScore ?? 0) }) else { continue }
                project.chapters[ci].lines[li].selectedTakeId = own.id
            }
        }
    }

    /// Finds the chapter a recording was named after, e.g. `00_Opening.wav.m4a` or `00_Opening(1).wav` -> `00_Opening.wav`.
    public static func chapterMatching(sourceFilename: String?, in chapters: [Chapter]) -> Chapter? {
        guard let sourceFilename else { return nil }
        let key = normalizedStem(sourceFilename)
        guard !key.isEmpty else { return nil }
        return chapters.first { normalizedStem($0.explicitFilename ?? $0.title) == key }
    }

    private static func normalizedStem(_ name: String) -> String {
        let audioExtensions: Set<String> = ["wav", "m4a", "mp3", "aac", "aif", "aiff", "caf", "flac"]
        var stem = name.precomposedStringWithCanonicalMapping.lowercased()
        while audioExtensions.contains((stem as NSString).pathExtension) {
            stem = (stem as NSString).deletingPathExtension
        }
        return stem
            .replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func splitOversizedWindow(
        start: Double,
        end: Double,
        clips: [EditableClipRef],
        envelope: AcousticEnvelope?,
        maxWindowSec: Double
    ) -> [(start: Double, end: Double)] {
        guard end - start > maxWindowSec else { return [(start, end)] }
        var windows: [(Double, Double)] = []
        var curStart = start
        while end - curStart > maxWindowSec {
            let targetCut = curStart + maxWindowSec * 0.80
            let searchLo = curStart + maxWindowSec * 0.45
            let searchHi = min(end - 5.0, curStart + maxWindowSec)
            guard searchHi > searchLo else { break }

            // Prefer splitting strictly outside any highlighted clip
            var cutPoint = targetCut
            if let env = envelope, env.frameCount > 0 {
                let loF = env.frameIndex(for: searchLo)
                let hiF = env.frameIndex(for: searchHi)
                var bestF = loF
                var bestRMS = Float.greatestFiniteMagnitude
                for f in loF...hiF {
                    let t = Double(f) * env.frameDuration
                    let insideClip = clips.contains { t >= $0.startTime && t <= $0.endTime }
                    if !insideClip && env.rms[f] < bestRMS {
                        bestRMS = env.rms[f]
                        bestF = f
                    }
                }
                cutPoint = Double(bestF) * env.frameDuration
            }
            if cutPoint <= curStart + 2.0 { cutPoint = targetCut }
            windows.append((curStart, cutPoint))
            curStart = cutPoint
        }
        windows.append((curStart, end))
        return windows
    }

    // MARK: - 4. Quiet-Valley Edge Snapper

    /// Gently snaps a dragged trim edge to the nearest low-RMS/low-ZCR silence valley within `±radiusSec`,
    /// returning the raw `time` untouched if no genuine quiet valley exists nearby (never jumps into loud vowels).
    public static func snapTimeToQuietValley(
        time: Double,
        envelope: AcousticEnvelope,
        minBound: Double,
        maxBound: Double,
        radiusSec: Double = 0.08
    ) -> Double {
        let clamped = max(minBound, min(maxBound, time))
        guard envelope.frameCount > 0 else { return clamped }
        let loTime = max(minBound, clamped - radiusSec)
        let hiTime = min(maxBound, clamped + radiusSec)
        let loF = envelope.frameIndex(for: loTime)
        let hiF = envelope.frameIndex(for: hiTime)
        guard hiF >= loF else { return clamped }

        var bestF = envelope.frameIndex(for: clamped)
        var bestCost = Float.greatestFiniteMagnitude
        var bestRMS = Float.greatestFiniteMagnitude

        for f in loF...hiF {
            let r = envelope.rms[f]
            let zPenalty: Float = (f < envelope.zcr.count && envelope.zcr[f] >= 0.18) ? 0.015 : 0.0
            let distPenalty = Float(abs(Double(f) * envelope.frameDuration - clamped)) * 0.012
            let cost = r + zPenalty + distPenalty
            if cost < bestCost {
                bestCost = cost
                bestRMS = r
                bestF = f
            }
        }
        guard bestRMS <= envelope.speechTailRMS * 1.45 else { return clamped }
        return max(minBound, min(maxBound, Double(bestF) * envelope.frameDuration))
    }

    private static func meanRMS(env: AcousticEnvelope, start: Double, end: Double) -> Float {
        guard env.frameCount > 0, end > start else { return 0 }
        let lo = env.frameIndex(for: start)
        let hi = min(env.frameCount - 1, max(lo, env.frameIndex(for: end)))
        var sumSq: Float = 0
        let count = hi - lo + 1
        for f in lo...hi {
            sumSq += env.rms[f] * env.rms[f]
        }
        return sqrt(sumSq / Float(max(1, count)))
    }
}
