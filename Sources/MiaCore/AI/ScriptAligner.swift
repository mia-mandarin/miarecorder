import Foundation

public struct ScriptAligner {
    public init() {}

    /// Aligns continuous ASR output (for a single recording session) to the project's script lines.
    /// Supports optional independent secondary CTC stream (SenseVoiceSmall) for dual-model fusion,
    /// anti-hallucination filtering, missing CJK recovery, strict precision/coverage guards,
    /// punctuation-driven clause-spliced multi-span takes, and non-overlapping monotonic enforcement.
    public static func alignSession(
        project: inout Project,
        sessionId: UUID,
        asrSegments: [ASRSegment],
        secondaryASRSegments: [ASRSegment]? = nil,
        vadSegments: [SpeechSegment]? = nil
    ) {
        let sessionEvents = project.events
            .filter { $0.sessionId == sessionId }
            .sorted { $0.timestamp < $1.timestamp }

        let excludedIntervals = buildExcludedIntervals(events: sessionEvents)
        let fusedASR: [ASRSegment]
        if let secondary = secondaryASRSegments, !secondary.isEmpty {
            fusedASR = fuseASRStreams(primary: asrSegments, secondary: secondary)
        } else {
            fusedASR = asrSegments
        }
        let filteredASR = fusedASR.filter { seg in
            !isMostlyInside(start: seg.startTime, end: seg.endTime, intervals: excludedIntervals)
        }

        if project.mode == .freeform {
            alignFreeform(project: &project, sessionId: sessionId, segments: filteredASR)
            return
        }

        // Flatten spoken script line references
        var lineRefs: [LineRef] = []
        var flatIndexById: [UUID: Int] = [:]
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                let line = project.chapters[ci].lines[li]
                if line.isNoteOnly || line.isAdLib { continue }
                let tokens = BilingualText.tokenize(line.spokenText)
                guard !tokens.isEmpty else { continue }
                flatIndexById[line.id] = lineRefs.count
                lineRefs.append(LineRef(ci: ci, li: li, lineId: line.id, tokens: tokens))
            }
        }

        guard !lineRefs.isEmpty else {
            alignFreeform(project: &project, sessionId: sessionId, segments: filteredASR)
            return
        }

        // Flatten ASR stream into timed WordTokens & normalized AlignedWords
        let (wordTokens, alignedWords) = buildWordStream(from: filteredASR, excludedIntervals: excludedIntervals)
        guard !alignedWords.isEmpty else { return }

        // Build inverted index & IDF-like weights so rare content words cleanly disambiguate out-of-order retakes
        var docFreq: [String: Int] = [:]
        var invertedIndex: [String: [Int]] = [:]
        for (idx, ref) in lineRefs.enumerated() {
            let unique = Set(ref.tokens)
            for tok in unique {
                docFreq[tok, default: 0] += 1
                invertedIndex[tok, default: []].append(idx)
            }
        }
        let numDocs = Double(max(1, lineRefs.count))
        func tokenWeight(_ tok: String) -> Double {
            let df = Double(docFreq[tok] ?? 1)
            return max(0.45, min(2.2, 0.7 + 0.45 * log((numDocs + 1.0) / (df + 0.5))))
        }

        // Walk cursor through alignedWords
        var takesByLineId: [UUID: [Take]] = [:]
        var adLibsAfterLineId: [UUID?: [ScriptLine]] = [:]
        var lastMatchedLineId: UUID?
        var expectedIdx = 0
        var unmatchedBuffer: [AlignedWord] = []

        func flushAdLib() {
            guard !unmatchedBuffer.isEmpty else { return }
            defer { unmatchedBuffer.removeAll(keepingCapacity: true) }
            guard unmatchedBuffer.count >= 5 else { return }
            let start = unmatchedBuffer.first!.startTime
            let end = unmatchedBuffer.last!.endTime
            guard end - start >= 1.0 else { return }

            let sliceTokens = extractUniqueWordTokens(from: unmatchedBuffer, wordTokens: wordTokens)
            let text = BilingualText.joinTokensForDisplay(sliceTokens.map(\.text))
            guard !text.isEmpty else { return }

            // In scripted mode, keep ad-libs visible in the editor for one-click recovery,
            // but default to excluded so word-practice drills and Whisper silence hallucinations
            // never pollute the exported cut.
            let take = Take(
                sessionId: sessionId,
                startTime: start,
                endTime: end,
                trimStart: start,
                trimEnd: end,
                transcript: text,
                words: sliceTokens
            )
            let targetChapterId: UUID
            if let lastId = lastMatchedLineId, let fIdx = flatIndexById[lastId] {
                targetChapterId = project.chapters[lineRefs[fIdx].ci].id
            } else {
                targetChapterId = project.chapters[0].id
            }
            let adLib = ScriptLine(
                chapterId: targetChapterId,
                text: text,
                spokenText: text,
                isAdLib: true,
                isExcluded: true,
                takes: [take],
                selectedTakeId: take.id
            )
            adLibsAfterLineId[lastMatchedLineId, default: []].append(adLib)
        }

        var pos = 0
        while pos < alignedWords.count {
            let focusedLineId = activeFocusedLineId(at: alignedWords[pos].startTime + 0.05, events: sessionEvents)
            let focusedIdx = focusedLineId.flatMap { flatIndexById[$0] }

            let candidates = gatherCandidates(
                pos: pos,
                alignedWords: alignedWords,
                lineRefs: lineRefs,
                expectedIdx: expectedIdx,
                focusedIdx: focusedIdx,
                invertedIndex: invertedIndex,
                docFreq: docFreq
            )

            var bestMatch: MatchCandidate?
            for candIdx in candidates {
                let ref = lineRefs[candIdx]
                guard let m = matchLineAt(
                    pos: pos,
                    alignedWords: alignedWords,
                    refTokens: ref.tokens,
                    lineFlatIdx: candIdx,
                    tokenWeight: tokenWeight
                ) else { continue }

                // Strict cross-chapter guard: disallow weak or noisy distant teleports
                if abs(candIdx - expectedIdx) > 12 {
                    guard m.isComplete && m.coverage >= 0.80 && m.precision >= 0.80 else { continue }
                }

                let precisionPenalty = m.precision < 0.72 ? -1.2 : 0.0
                let qualityScore = (m.coverage * 0.50 + m.precision * 0.50) * 6.5 + min(m.score, 6.0) * 0.15 + precisionPenalty
                var orderBonus = 0.0
                if let focusedIdx, candIdx == focusedIdx {
                    orderBonus = 1.6
                } else {
                    let dist = candIdx - expectedIdx
                    if dist == 0 {
                        orderBonus = 1.05
                    } else if dist == -1 {
                        orderBonus = 0.75
                    } else if dist == 1 {
                        orderBonus = 0.60
                    } else if dist >= -3 && dist <= 4 {
                        orderBonus = 0.25
                    } else if abs(dist) > 10 {
                        orderBonus = -0.45
                    }
                }
                let rankScore = qualityScore + orderBonus + (m.isComplete ? 0.45 : 0.0)

                if bestMatch == nil || rankScore > bestMatch!.rankScore {
                    bestMatch = MatchCandidate(
                        lineFlatIdx: candIdx,
                        startPos: m.startPos,
                        endPos: m.endPos,
                        score: m.score,
                        rankScore: rankScore,
                        coverage: m.coverage,
                        precision: m.precision,
                        isComplete: m.isComplete,
                        alignedRefByStreamIndex: m.alignedRefByStreamIndex
                    )
                }
            }

            if let match = bestMatch {
                // Push any leading skipped false-start words into unmatchedBuffer before committing the matched take
                if match.startPos > pos {
                    unmatchedBuffer.append(contentsOf: alignedWords[pos..<match.startPos])
                }
                flushAdLib()

                let startIdx = max(pos, min(alignedWords.count - 1, match.startPos))
                let endIdx = max(startIdx + 1, match.endPos)
                let startWord = alignedWords[startIdx]
                let endWord = alignedWords[endIdx - 1]
                let padStart = min(0.08, max(0.0, startWord.gapBefore * 0.45))
                let padEnd = min(0.18, max(0.0, endWord.gapAfter * 0.50))
                let takeStart = max(0, startWord.startTime - padStart)
                let takeEnd = max(takeStart + 0.08, endWord.endTime + padEnd)

                let sliceAligned = Array(alignedWords[startIdx..<endIdx])
                var sliceWords = extractUniqueWordTokens(from: sliceAligned, wordTokens: wordTokens)
                var localAlignedRef: [Int: Int] = [:]
                for (globalIdx, refIdx) in match.alignedRefByStreamIndex {
                    let rel = globalIdx - startIdx
                    if rel >= 0 && rel < sliceAligned.count {
                        localAlignedRef[rel] = refIdx
                    }
                }
                let nextRawStart = endIdx < alignedWords.count ? alignedWords[endIdx].startTime : nil
                let (tightStart, tightEnd) = applyStumbleMuting(
                    sliceAligned: sliceAligned,
                    sliceWords: &sliceWords,
                    alignedRefByLocalIndex: localAlignedRef,
                    refCount: lineRefs[match.lineFlatIdx].tokens.count,
                    fallbackStart: takeStart,
                    fallbackEnd: takeEnd,
                    nextRawWordStart: nextRawStart
                )
                let transcript = BilingualText.joinTokensForDisplay(sliceWords.filter { !$0.isMuted }.map(\.text))

                let targetId = lineRefs[match.lineFlatIdx].lineId
                let isStarred = isTakeStarred(
                    segStart: tightStart,
                    segEnd: tightEnd,
                    targetLineId: targetId,
                    events: sessionEvents
                )

                let take = Take(
                    sessionId: sessionId,
                    startTime: takeStart,
                    endTime: takeEnd,
                    trimStart: tightStart,
                    trimEnd: tightEnd,
                    hardMaxEnd: nextRawStart.map { $0 - 0.02 },
                    transcript: transcript.isEmpty ? BilingualText.joinTokensForDisplay(sliceWords.map(\.text)) : transcript,
                    words: sliceWords,
                    isStarred: isStarred
                )
                takesByLineId[targetId, default: []].append(take)
                lastMatchedLineId = targetId

                // Advance expectedIdx when moving forward cleanly
                if match.isComplete {
                    let dist = match.lineFlatIdx - expectedIdx
                    if dist >= -1 && dist <= 8 {
                        expectedIdx = match.lineFlatIdx + 1
                    } else if dist > 8 {
                        // Only jump forward strongly on high-confidence complete match
                        if match.coverage >= 0.72 {
                            expectedIdx = match.lineFlatIdx + 1
                        }
                    }
                } else {
                    expectedIdx = max(expectedIdx, match.lineFlatIdx)
                }

                pos = endIdx
            } else {
                unmatchedBuffer.append(alignedWords[pos])
                pos += 1
            }
        }
        flushAdLib()

        // Apply takes idempotently for this session
        for ci in project.chapters.indices {
            project.chapters[ci].lines.removeAll { line in
                line.isAdLib && line.takes.allSatisfy { $0.sessionId == sessionId }
            }

            var rebuilt: [ScriptLine] = []
            for var line in project.chapters[ci].lines {
                line.takes.removeAll { $0.sessionId == sessionId }
                if let newTakes = takesByLineId[line.id] {
                    line.takes.append(contentsOf: newTakes)
                    line.takes = project.inRecordingOrder(line.takes)
                }
                if !line.takes.isEmpty {
                    line.selectedTakeId = chooseDefaultTakeId(for: line)
                }
                rebuilt.append(line)

                if let ads = adLibsAfterLineId[line.id] {
                    rebuilt.append(contentsOf: ads)
                }
            }

            if ci == 0, let leadingAds = adLibsAfterLineId[nil] {
                rebuilt.insert(contentsOf: leadingAds, at: 0)
            }
            project.chapters[ci].lines = rebuilt
        }

        // Script-first in-memory gap recovery across unmatched / low-coverage lines (no duration cap!)
        recoverMissingLinesFromCTC(
            project: &project,
            sessionId: sessionId,
            stream: alignedWords,
            wordTokens: wordTokens
        )

        // Assemble punctuation-driven clause-spliced multi-span takes for weak/stuttered lines
        assembleClauseSplicedTakes(
            project: &project,
            sessionId: sessionId,
            primaryStream: alignedWords,
            primaryWordTokens: wordTokens,
            secondaryASRSegments: secondaryASRSegments
        )

        // Strictly enforce chronological non-overlapping spans across lines
        enforceNonOverlappingMonotonicSpans(in: &project, sessionId: sessionId)

        // Run literal CTC stutter & boundary scrubber across every selected take when CTC words exist
        if let ctcSegs = secondaryASRSegments, !ctcSegs.isEmpty {
            let ctcWords = ctcSegs.flatMap(\.words).sorted { $0.startTime < $1.startTime }
            scrubProjectTakesWithCTC(in: &project, sessionId: sessionId, ctcWords: ctcWords)
            enforceNonOverlappingMonotonicSpans(in: &project, sessionId: sessionId)
        }

        _ = vadSegments
    }

    /// Instant standalone silence trim mode (no Whisper required).
    public static func applyQuickSilenceTrim(
        project: inout Project,
        sessionId: UUID,
        vadSegments: [SpeechSegment]
    ) {
        let filtered = vadSegments.filter { $0.duration >= 0.18 }
        guard !filtered.isEmpty else { return }

        if LineRecording.isLineRecorded(sessionId: sessionId, in: project) {
            LineRecording.trimToSpeech(project: &project, sessionId: sessionId, speech: filtered)
            return
        }

        let sessionEvents = project.events.filter { $0.sessionId == sessionId }.sorted { $0.timestamp < $1.timestamp }
        let excluded = buildExcludedIntervals(events: sessionEvents)
        let cleanSegs = filtered.filter { !isMostlyInside(start: $0.start, end: $0.end, intervals: excluded) }
        guard !cleanSegs.isEmpty else { return }

        let hasFocusEvents = sessionEvents.contains {
            if case .lineFocus = $0.kind { return true }
            return false
        }

        if project.mode == .freeform || project.spokenLines.isEmpty {
            let chapterId = project.chapters.first?.id ?? UUID()
            var chapter = project.chapters.first ?? Chapter(id: chapterId, title: "自由录音", lines: [])
            // Sentences from other recordings stay
            let others = project.allLines.compactMap { line -> ScriptLine? in
                var kept = line
                kept.chapterId = chapterId
                kept.takes.removeAll { $0.sessionId == sessionId }
                if !kept.takes.contains(where: { $0.id == kept.selectedTakeId }) { kept.selectedTakeId = kept.takes.last?.id }
                return kept.takes.isEmpty ? nil : kept
            }
            chapter.lines = others + cleanSegs.enumerated().map { idx, seg in
                let take = Take(
                    sessionId: sessionId,
                    startTime: seg.start,
                    endTime: seg.end,
                    transcript: "片段 \(idx + 1) (\(String(format: "%.1f", seg.duration))s)"
                )
                return ScriptLine(
                    chapterId: chapter.id,
                    text: "片段 \(idx + 1)",
                    spokenText: "",
                    isAdLib: true,
                    takes: [take],
                    selectedTakeId: take.id
                )
            }
            project.chapters = [chapter]
            return
        }

        if hasFocusEvents {
            var byLine: [UUID: [Take]] = [:]
            for seg in cleanSegs {
                if let lineId = activeFocusedLineId(at: seg.start + 0.05, events: sessionEvents) {
                    byLine[lineId, default: []].append(Take(
                        sessionId: sessionId,
                        startTime: seg.start,
                        endTime: seg.end,
                        transcript: "片段 (\(String(format: "%.1f", seg.duration))s)"
                    ))
                }
            }
            for ci in project.chapters.indices {
                for li in project.chapters[ci].lines.indices {
                    let id = project.chapters[ci].lines[li].id
                    if let takes = byLine[id], !takes.isEmpty {
                        project.chapters[ci].lines[li].takes.removeAll { $0.sessionId == sessionId }
                        project.chapters[ci].lines[li].takes.append(contentsOf: takes)
                        project.chapters[ci].lines[li].selectedTakeId = takes.last?.id
                    }
                }
            }
            return
        }

        var segIdx = 0
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                if project.chapters[ci].lines[li].isNoteOnly { continue }
                guard segIdx < cleanSegs.count else { return }
                let seg = cleanSegs[segIdx]
                segIdx += 1
                let take = Take(
                    sessionId: sessionId,
                    startTime: seg.start,
                    endTime: seg.end,
                    transcript: project.chapters[ci].lines[li].spokenText
                )
                project.chapters[ci].lines[li].takes.removeAll { $0.sessionId == sessionId }
                project.chapters[ci].lines[li].takes.append(take)
                project.chapters[ci].lines[li].selectedTakeId = take.id
            }
        }
    }

    // MARK: - Word-Stream Local Alignment Internals

    private struct LineRef {
        let ci: Int
        let li: Int
        let lineId: UUID
        let tokens: [String]
    }

    private struct AlignedWord {
        let norm: String
        let wordTokenIndex: Int
        let startTime: Double
        let endTime: Double
        var gapBefore: Double
        var gapAfter: Double
        let endsSentence: Bool
    }

    /// Re-runs backtracked DP word-level stumble muting on a single take against its script reference.
    /// Used by Pass 2 `ScriptConditionedRefiner` after script-prompted DTW re-transcription.
    public static func refineTakeWordMuting(take: inout Take, spokenText: String) {
        let refTokens = BilingualText.tokenize(spokenText)
        guard !refTokens.isEmpty, !take.words.isEmpty else { return }

        // Reset prior mute flags before re-evaluating cleanly
        for i in take.words.indices {
            take.words[i].isMuted = false
        }

        let fakeSeg = ASRSegment(
            startTime: take.startTime,
            endTime: take.endTime,
            text: take.words.map(\.text).joined(separator: " "),
            words: take.words
        )
        let (_, alignedWords) = buildWordStream(from: [fakeSeg], excludedIntervals: [])
        guard !alignedWords.isEmpty else { return }

        let unitWeight: (String) -> Double = { _ in 1.0 }
        guard let match = matchLineAt(
            pos: 0,
            alignedWords: alignedWords,
            refTokens: refTokens,
            lineFlatIdx: 0,
            tokenWeight: unitWeight,
            maxWindowOverride: alignedWords.count,
            allowBridgeOverride: true
        ) else { return }

        let (tightStart, tightEnd) = applyStumbleMuting(
            sliceAligned: alignedWords,
            sliceWords: &take.words,
            alignedRefByLocalIndex: match.alignedRefByStreamIndex,
            refCount: refTokens.count,
            fallbackStart: take.trimStart,
            fallbackEnd: take.trimEnd
        )
        take.trimStart = tightStart
        take.trimEnd = tightEnd
        let cleaned = BilingualText.joinTokensForDisplay(take.words.filter { !$0.isMuted }.map(\.text))
        if !cleaned.isEmpty {
            take.transcript = cleaned
        }
    }

    /// Pure script-driven muting rule backed by Gotoh affine-gap Viterbi alignment:
    /// - Tokens matched to the reference script (`alignedRefByLocalIndex`) are KEPT and tagged with `matchedRefIndex`.
    /// - Exact-slot phonetic realizations sitting strictly between `rPrev` and `rNext` (`rNext > rPrev + 1`)
    ///   when muted count fits inside `missingCount = rNext - rPrev - 1` are rescued and tagged sequentially.
    /// - Every remaining unaligned token (landed in the insertion gap state `I_S`) is PROVABLY off-script and MUTED.
    /// - When leading (`r = 0`) or trailing (`r = refCount - 1`) script tokens remain unmatched, edges are NOT tightened past fallback bounds.
    private static func applyStumbleMuting(
        sliceAligned: [AlignedWord],
        sliceWords: inout [WordToken],
        alignedRefByLocalIndex: [Int: Int],
        refCount: Int,
        fallbackStart: Double,
        fallbackEnd: Double,
        nextRawWordStart: Double? = nil
    ) -> (Double, Double) {
        guard !sliceAligned.isEmpty, !sliceWords.isEmpty, !alignedRefByLocalIndex.isEmpty else {
            return (fallbackStart, fallbackEnd)
        }

        // Map original global wordTokenIndex -> local index in sliceWords
        var tokenIdxToLocal: [Int: Int] = [:]
        var seen = Set<Int>()
        var nextLocal = 0
        for aw in sliceAligned {
            if seen.insert(aw.wordTokenIndex).inserted {
                tokenIdxToLocal[aw.wordTokenIndex] = nextLocal
                nextLocal += 1
            }
        }

        var keptRefByLocalWord: [Int: Int] = [:]
        for (idx, aw) in sliceAligned.enumerated() {
            guard let localWIdx = tokenIdxToLocal[aw.wordTokenIndex], localWIdx < sliceWords.count else { continue }
            if let refIdx = alignedRefByLocalIndex[idx] {
                if let existing = keptRefByLocalWord[localWIdx] {
                    keptRefByLocalWord[localWIdx] = max(existing, refIdx)
                } else {
                    keptRefByLocalWord[localWIdx] = refIdx
                }
            }
        }

        // Exact-slot rescue: if a gap between consecutive kept words corresponds to missing script token(s)
        // (`rNext > rPrev + 1`) and the number of unaligned words strictly inside fits in `missingCount`,
        // preserve them as the spoken phonetic realization instead of muting them!
        let sortedKeptLocal = keptRefByLocalWord.keys.sorted()
        if sortedKeptLocal.count >= 2 {
            for k in 1..<sortedKeptLocal.count {
                let wiPrev = sortedKeptLocal[k - 1]
                let wiNext = sortedKeptLocal[k]
                guard wiNext > wiPrev + 1,
                      let rPrev = keptRefByLocalWord[wiPrev],
                      let rNext = keptRefByLocalWord[wiNext] else { continue }
                let missingCount = rNext - rPrev - 1
                let insideCount = wiNext - wiPrev - 1
                if missingCount >= 1 && insideCount >= 1 && insideCount <= missingCount {
                    for offset in 0..<insideCount {
                        keptRefByLocalWord[wiPrev + 1 + offset] = rPrev + 1 + offset
                    }
                }
            }
        }

        for wi in sliceWords.indices {
            if let refIdx = keptRefByLocalWord[wi] {
                sliceWords[wi].isMuted = false
                sliceWords[wi].matchedRefIndex = refIdx
            } else {
                sliceWords[wi].isMuted = true
                sliceWords[wi].matchedRefIndex = nil
            }
        }

        // Tighten [trimStart, trimEnd] to kept words while leaving acoustic tail room (+0.22..0.30s)
        // when no muted trailing word follows, and NEVER tightening past unmatched leading/trailing script tokens.
        let keptIndicesFinal = sliceWords.indices.filter { !sliceWords[$0].isMuted }
        if let firstIdx = keptIndicesFinal.first, let lastIdx = keptIndicesFinal.last {
            let first = sliceWords[firstIdx]
            let last = sliceWords[lastIdx]
            let matchedRefs = keptIndicesFinal.compactMap { sliceWords[$0].matchedRefIndex }
            let firstMatchedRef = matchedRefs.min() ?? 0
            let lastMatchedRef = matchedRefs.max() ?? max(0, refCount - 1)
            let hasMutedTrailing = (lastIdx + 1 < sliceWords.count) && sliceWords[(lastIdx + 1)...].contains(where: \.isMuted)

            let start: Double
            if firstMatchedRef > 0 {
                start = min(fallbackStart, first.startTime - 0.06)
            } else {
                start = max(fallbackStart, first.startTime - 0.06)
            }

            var end: Double
            if hasMutedTrailing {
                let nextMutedStart = sliceWords[(lastIdx + 1)...].first(where: \.isMuted)?.startTime ?? (last.endTime + 0.12)
                if lastMatchedRef < refCount - 1 {
                    end = max(start + 0.05, max(fallbackEnd, last.endTime + 0.22))
                } else {
                    end = max(start + 0.05, min(nextMutedStart - 0.015, last.endTime + 0.14))
                }
            } else if lastMatchedRef < refCount - 1 {
                end = max(fallbackEnd, last.endTime + 0.22)
            } else {
                end = min(max(fallbackEnd, last.endTime + 0.22), last.endTime + 0.30)
            }
            // Strictly clamp end before the immediately following raw word so tail padding never bleeds into it!
            if let nextWordStart = nextRawWordStart {
                end = max(start + 0.05, min(end, nextWordStart - 0.02))
            }
            return (min(start, end - 0.05), max(start + 0.05, end))
        }
        return (fallbackStart, fallbackEnd)
    }

    /// Returns the set of reference token indices covered by the unmuted words of a take.
    /// For multi-character CJK `WordToken`s (e.g. `"不好意思"` where `matchedRefIndex` stores only the final char),
    /// runs `buildWordStream` + `matchLineAt` so EVERY individual covered token index is returned accurately.
    public static func coveredRefIndices(of take: Take, refTokens: [String]) -> Set<Int> {
        guard !refTokens.isEmpty else { return [] }
        let unmuted = take.words.filter { !$0.isMuted }
        let hasMultiTokenWord = unmuted.contains { BilingualText.tokenize($0.text).count > 1 }
        if !hasMultiTokenWord {
            let tagged = Set(unmuted.compactMap(\.matchedRefIndex).filter { $0 >= 0 && $0 < refTokens.count })
            if !tagged.isEmpty {
                return tagged
            }
        }
        guard !unmuted.isEmpty else { return [] }
        let fakeSeg = ASRSegment(
            startTime: unmuted.first!.startTime,
            endTime: unmuted.last!.endTime,
            text: "",
            words: unmuted
        )
        let (_, alignedWords) = buildWordStream(from: [fakeSeg], excludedIntervals: [])
        guard !alignedWords.isEmpty,
              let m = matchLineAt(
                pos: 0,
                alignedWords: alignedWords,
                refTokens: refTokens,
                lineFlatIdx: 0,
                tokenWeight: { _ in 1.0 },
                maxWindowOverride: alignedWords.count,
                allowBridgeOverride: true
              ) else {
            return []
        }
        return Set(m.alignedRefByStreamIndex.values.filter { $0 >= 0 && $0 < refTokens.count })
    }

    private struct MatchResult {
        let startPos: Int
        let endPos: Int
        let score: Double
        let coverage: Double
        let precision: Double
        let isComplete: Bool
        let alignedRefByStreamIndex: [Int: Int]
    }

    private struct MatchCandidate {
        let lineFlatIdx: Int
        let startPos: Int
        let endPos: Int
        let score: Double
        let rankScore: Double
        let coverage: Double
        let precision: Double
        let isComplete: Bool
        let alignedRefByStreamIndex: [Int: Int]
    }

    private static func buildWordStream(
        from segments: [ASRSegment],
        excludedIntervals: [(Double, Double)]
    ) -> ([WordToken], [AlignedWord]) {
        var wordTokens: [WordToken] = []
        let sortedSegs = segments.sorted { $0.startTime < $1.startTime }

        for seg in sortedSegs {
            if seg.words.isEmpty {
                let raw = BilingualText.tokenize(seg.text)
                guard !raw.isEmpty else { continue }
                let step = max(0.05, (seg.endTime - seg.startTime) / Double(raw.count))
                for (i, tok) in raw.enumerated() {
                    let s = seg.startTime + Double(i) * step
                    let e = s + step
                    let isLast = (i == raw.count - 1)
                    if !isMostlyInside(start: s, end: e, intervals: excludedIntervals) {
                        wordTokens.append(WordToken(
                            text: tok,
                            startTime: s,
                            endTime: e,
                            confidence: 0.8,
                            isMuted: false,
                            followedBySentenceBreak: isLast
                        ))
                    }
                }
            } else {
                for w in seg.words {
                    if !isMostlyInside(start: w.startTime, end: w.endTime, intervals: excludedIntervals) {
                        wordTokens.append(w)
                    }
                }
            }
        }

        wordTokens.sort { a, b in
            if a.startTime == b.startTime { return a.endTime < b.endTime }
            return a.startTime < b.startTime
        }

        var aligned: [AlignedWord] = []
        for (wi, wt) in wordTokens.enumerated() {
            let subTokens = BilingualText.tokenize(wt.text)
            guard !subTokens.isEmpty else { continue }
            let dur = max(0.02, wt.endTime - wt.startTime)
            let step = dur / Double(subTokens.count)
            for (si, tok) in subTokens.enumerated() {
                let s = wt.startTime + Double(si) * step
                let e = s + step
                let ends = (si == subTokens.count - 1) && wt.followedBySentenceBreak
                aligned.append(AlignedWord(
                    norm: tok,
                    wordTokenIndex: wi,
                    startTime: s,
                    endTime: e,
                    gapBefore: 0,
                    gapAfter: 0,
                    endsSentence: ends
                ))
            }
        }

        for i in aligned.indices {
            if i == 0 {
                aligned[i].gapBefore = 1.0
            } else {
                aligned[i].gapBefore = max(0, aligned[i].startTime - aligned[i - 1].endTime)
            }
            if i == aligned.count - 1 {
                aligned[i].gapAfter = 1.0
            } else {
                aligned[i].gapAfter = max(0, aligned[i + 1].startTime - aligned[i].endTime)
            }
        }

        return (wordTokens, aligned)
    }

    private static func extractUniqueWordTokens(from slice: [AlignedWord], wordTokens: [WordToken]) -> [WordToken] {
        var seen = Set<Int>()
        var result: [WordToken] = []
        for aw in slice {
            if seen.insert(aw.wordTokenIndex).inserted, aw.wordTokenIndex < wordTokens.count {
                result.append(wordTokens[aw.wordTokenIndex])
            }
        }
        return result
    }

    private static func gatherCandidates(
        pos: Int,
        alignedWords: [AlignedWord],
        lineRefs: [LineRef],
        expectedIdx: Int,
        focusedIdx: Int?,
        invertedIndex: [String: [Int]],
        docFreq: [String: Int]
    ) -> [Int] {
        var candidates = Set<Int>()
        let lo = max(0, expectedIdx - 3)
        let hi = min(lineRefs.count - 1, expectedIdx + 5)
        if lo <= hi {
            for i in lo...hi { candidates.insert(i) }
        }
        if let focusedIdx, focusedIdx >= 0, focusedIdx < lineRefs.count {
            candidates.insert(focusedIdx)
        }

        // Inverted index vote over the next ~10 words to discover out-of-order retakes
        let lookaheadEnd = min(alignedWords.count, pos + 10)
        var votes: [Int: Double] = [:]
        for i in pos..<lookaheadEnd {
            let tok = alignedWords[i].norm
            guard let postings = invertedIndex[tok] else { continue }
            let df = Double(docFreq[tok] ?? 1)
            let w = 1.0 / log(2.0 + df)
            for lineIdx in postings {
                votes[lineIdx, default: 0] += w
            }
            // Stop looking past a big silence unless buffer is tiny
            if i > pos + 2 && alignedWords[i].gapAfter >= 1.8 {
                break
            }
        }

        // Break ties explicitly: dictionary order changes with every launch, and results would with it
        let ranked = votes.sorted {
            ($1.value, abs($0.key - expectedIdx), $0.key) < ($0.value, abs($1.key - expectedIdx), $1.key)
        }
        for (lineIdx, _) in ranked.prefix(6) {
            candidates.insert(lineIdx)
        }

        return Array(candidates).sorted()
    }

    private static func matchLineAt(
        pos: Int,
        alignedWords: [AlignedWord],
        refTokens: [String],
        lineFlatIdx: Int,
        tokenWeight: (String) -> Double,
        maxWindowOverride: Int? = nil,
        allowBridgeOverride: Bool = false
    ) -> MatchResult? {
        _ = lineFlatIdx
        let R = refTokens.count
        guard R > 0, pos < alignedWords.count else { return nil }

        let maxWindow = min(alignedWords.count - pos, maxWindowOverride ?? max(R + 10, Int(Double(R) * 2.0)))
        guard maxWindow > 0 else { return nil }

        // Allow bridging mid-sentence pauses up to 3.8s (AudioDSP safely collapses long verified silences),
        // while still splitting immediately on restarts of the same line!
        var W = maxWindow
        if !allowBridgeOverride {
            for j in 1..<maxWindow {
                let aw = alignedWords[pos + j]
                if aw.gapBefore >= 3.8 {
                    W = j
                    break
                }
                // Restart after a short breath (>= 0.15s) matching the first 2 reference tokens
                if j >= 2 && aw.gapBefore >= 0.15 && tokenFuzzySim(aw.norm, refTokens[0]) >= 0.72 {
                    if R < 2 || (pos + j + 1 < alignedWords.count && tokenFuzzySim(alignedWords[pos + j + 1].norm, refTokens[1]) >= 0.70) {
                        W = j
                        break
                    }
                }
                // Rapid zero-pause restart matching the first 3 reference tokens
                if j >= 4 && R >= 4 && aw.gapBefore >= 0.05 && pos + j + 2 < alignedWords.count {
                    if tokenFuzzySim(aw.norm, refTokens[0]) >= 0.75
                        && tokenFuzzySim(alignedWords[pos + j + 1].norm, refTokens[1]) >= 0.72
                        && tokenFuzzySim(alignedWords[pos + j + 2].norm, refTokens[2]) >= 0.72 {
                        W = j
                        break
                    }
                }
            }
        }

        // Quick pre-check: the start of the stream slice must actually match the start of the candidate line
        if !allowBridgeOverride {
            let isFirstRefSingleCJK = refTokens[0].count == 1
                && (refTokens[0].unicodeScalars.first.map(BilingualText.isCJK) ?? false)
            var firstWindowHit = false
            let quickEnd = min(pos + min(W, 2), alignedWords.count)
            let refPrefixLen = R <= 2 ? R : min(R, 3)
            for j in pos..<quickEnd {
                let st = alignedWords[j].norm
                if refTokens.prefix(refPrefixLen).contains(where: { tokenFuzzySim(st, $0) >= 0.58 }) {
                    firstWindowHit = true
                    break
                }
                // Allow code-switched single-CJK line start (e.g. "个 is..." heard as "g is...")
                if isFirstRefSingleCJK && !BilingualText.containsCJK(st) && st.count >= 1 && st.count <= 6 {
                    if R == 1 || (j + 1 < pos + W && j + 1 < alignedWords.count && tokenFuzzySim(alignedWords[j + 1].norm, refTokens[1]) >= 0.58) {
                        firstWindowHit = true
                        break
                    }
                }
                if R >= 2 {
                    for r in 0..<min(R - 1, refPrefixLen) {
                        if compoundSim(st, refTokens[r] + refTokens[r + 1]) >= 0.62 {
                            firstWindowHit = true
                            break
                        }
                    }
                }
                if firstWindowHit { break }
            }
            guard firstWindowHit else { return nil }
        }

        // Gotoh 3-state Affine-Gap Monotonic Viterbi DP (`M`, `IS`, `IR`) with recency tie-breaker.
        // State 0 = M (match/sub/compound), State 1 = IR (skip reference token), State 2 = IS (skip stream insertion block).
        // Opening a single contiguous insertion block (e.g. false start "[i', le, you, to]" or practice drill)
        // costs `gapOpen = -0.80` once + `gapExtend = -0.18` per extra token, cleanly outperforming scattered matches!
        let negInf = -1e9
        let gapOpen = 0.80
        let gapExtend = 0.18

        var dpM = Array(repeating: Array(repeating: negInf, count: W + 1), count: R + 1)
        var dpIR = Array(repeating: Array(repeating: negInf, count: W + 1), count: R + 1)
        var dpIS = Array(repeating: Array(repeating: negInf, count: W + 1), count: R + 1)

        var matchedM = Array(repeating: Array(repeating: 0.0, count: W + 1), count: R + 1)
        var matchedIR = Array(repeating: Array(repeating: 0.0, count: W + 1), count: R + 1)
        var matchedIS = Array(repeating: Array(repeating: 0.0, count: W + 1), count: R + 1)

        var startM = Array(repeating: Array(repeating: pos, count: W + 1), count: R + 1)
        var startIR = Array(repeating: Array(repeating: pos, count: W + 1), count: R + 1)
        var startIS = Array(repeating: Array(repeating: pos, count: W + 1), count: R + 1)

        // Backpointers encode (prevState << 3) | opCode
        // opCode: 0 = diag, 1 = skipRef, 2 = skipStream, 3 = compound2to1, 4 = compound1to2
        var backM = Array(repeating: Array(repeating: UInt8(0), count: W + 1), count: R + 1)
        var backIR = Array(repeating: Array(repeating: UInt8(1), count: W + 1), count: R + 1)
        var backIS = Array(repeating: Array(repeating: UInt8(2), count: W + 1), count: R + 1)

        dpM[0][0] = 0.0
        for r in 1...R {
            let skipCost = 0.55 * tokenWeight(refTokens[r - 1])
            let fromM = dpM[r - 1][0] - skipCost
            let fromIR = dpIR[r - 1][0] - skipCost
            if fromIR >= fromM {
                dpIR[r][0] = fromIR
                backIR[r][0] = (1 << 3) | 1
            } else {
                dpIR[r][0] = fromM
                backIR[r][0] = (0 << 3) | 1
            }
            startIR[r][0] = pos
        }
        for c in 1...W {
            let prev = alignedWords[pos + c - 1]
            let crossesBreak = !allowBridgeOverride && (prev.endsSentence || prev.gapAfter >= 0.40)
            let cost = crossesBreak ? 4.0 : (c == 1 ? gapOpen : gapExtend)
            let fromM = dpM[0][c - 1] - cost
            let fromIS = dpIS[0][c - 1] - (crossesBreak ? 4.0 : gapExtend)
            if fromIS >= fromM {
                dpIS[0][c] = fromIS
                backIS[0][c] = (2 << 3) | 2
            } else {
                dpIS[0][c] = fromM
                backIS[0][c] = (0 << 3) | 2
            }
            startIS[0][c] = pos + c
        }

        func bestOfThree(_ r: Int, _ c: Int) -> (score: Double, matched: Double, start: Int, state: UInt8) {
            let m = dpM[r][c], ir = dpIR[r][c], ins = dpIS[r][c]
            if m >= ir && m >= ins { return (m, matchedM[r][c], startM[r][c], 0) }
            if ir >= ins { return (ir, matchedIR[r][c], startIR[r][c], 1) }
            return (ins, matchedIS[r][c], startIS[r][c], 2)
        }

        let invW = 1.0 / Double(max(1, W))
        for r in 1...R {
            let rt = refTokens[r - 1]
            let rw = tokenWeight(rt)
            let skipRefCost = 0.55 * rw
            for c in 1...W {
                let st = alignedWords[pos + c - 1].norm
                let sim = tokenFuzzySim(st, rt)
                // Tiny recency bias so repeated words/phrases deterministically align to the FINAL clean utterance!
                let recencyBias = 0.025 * Double(c) * invW

                // --- IR[r][c]: skip reference token R[r-1] ---
                let irPrev = bestOfThree(r - 1, c)
                dpIR[r][c] = irPrev.score - skipRefCost
                matchedIR[r][c] = irPrev.matched
                startIR[r][c] = irPrev.start
                backIR[r][c] = (irPrev.state << 3) | 1

                // --- IS[r][c]: skip stream token S[c-1] (affine insertion block!) ---
                // Strongly penalize crossing an inter-sentence silence break so short lines
                // cannot bridge across a sentence pause to steal words from the next line.
                let prevStreamBreak = !allowBridgeOverride && c >= 2
                    && alignedWords[pos + c - 2].endsSentence
                    && alignedWords[pos + c - 1].gapBefore >= 0.65
                let breakPenalty = prevStreamBreak ? 1.50 : 0.0
                let openFromM = dpM[r][c - 1] - gapOpen - breakPenalty
                let openFromIR = dpIR[r][c - 1] - gapOpen - breakPenalty
                let extFromIS = dpIS[r][c - 1] - gapExtend - breakPenalty
                if extFromIS >= openFromM && extFromIS >= openFromIR {
                    dpIS[r][c] = extFromIS
                    matchedIS[r][c] = matchedIS[r][c - 1]
                    startIS[r][c] = startIS[r][c - 1]
                    backIS[r][c] = (2 << 3) | 2
                } else if openFromM >= openFromIR {
                    dpIS[r][c] = openFromM
                    matchedIS[r][c] = matchedM[r][c - 1]
                    startIS[r][c] = startM[r][c - 1]
                    backIS[r][c] = (0 << 3) | 2
                } else {
                    dpIS[r][c] = openFromIR
                    matchedIS[r][c] = matchedIR[r][c - 1]
                    startIS[r][c] = startIR[r][c - 1]
                    backIS[r][c] = (1 << 3) | 2
                }

                // --- M[r][c]: align R[r-1] <-> S[c-1] (or compound 2-to-1 / 1-to-2) ---
                var bestM = negInf
                var bestMRef = 0.0
                var bestMStart = pos
                var bestMBack: UInt8 = 0

                let prevDiag = bestOfThree(r - 1, c - 1)
                let diagDelta: Double
                let refGain: Double
                let isSingleCJKPhoneticCandidate = rt.count == 1
                    && (rt.unicodeScalars.first.map(BilingualText.isCJK) ?? false)
                    && !BilingualText.containsCJK(st)
                    && st.count >= 1 && st.count <= 6
                    && !(r >= 2 && tokenFuzzySim(st, refTokens[r - 2]) >= 0.72)
                    && !(r < R && tokenFuzzySim(st, refTokens[r]) >= 0.72)
                if sim >= 0.60 {
                    diagDelta = rw * (0.4 + 1.0 * sim) + recencyBias
                    refGain = sim
                } else if isSingleCJKPhoneticCandidate {
                    // Code-switched single CJK char heard phonetically by CTC (e.g. "door" <-> "朵", "shoue" <-> "束")
                    diagDelta = rw * 0.55 + recencyBias
                    refGain = 0.78
                } else {
                    // Allow 1-to-1 phonetic substitution inside Gotoh M-state (cost -0.35, strictly
                    // cheaper than deleting 1 ref + inserting 1 stream = -1.35) so slightly misspelled
                    // real spoken words (e.g. "wild veiles" <-> "wheeled vehicles") are preserved instead
                    // of deleted! True off-script insertion blocks (no ref token missing) still route cleanly
                    // into IS (-0.80 open, -0.18 extend) and get muted!
                    // Keep refGain = 0.0 so unrelated noise never inflates coverage/precision.
                    diagDelta = -0.35
                    refGain = 0.0
                }
                let diagScore = prevDiag.score + diagDelta
                if diagScore > bestM {
                    bestM = diagScore
                    bestMRef = prevDiag.matched + refGain
                    bestMStart = (r == 1) ? (pos + c - 1) : prevDiag.start
                    bestMBack = (prevDiag.state << 3) | 0
                }

                // 2-to-1 compound match: ref[r-2] + ref[r-1] <-> stream[c-1]
                // Never glue a CJK ideograph onto a non-CJK Latin word (prevents "lens" swallowing "lens张"!).
                if r >= 2 && sim < 0.85 {
                    let prevRT = refTokens[r - 2]
                    let prevIsCJK = BilingualText.containsCJK(prevRT)
                    let rtIsCJK = BilingualText.containsCJK(rt)
                    let sameScript2to1 = (prevIsCJK == rtIsCJK) && (BilingualText.containsCJK(st) == rtIsCJK)
                    if sameScript2to1 {
                        let comp = compoundSim(st, prevRT + rt)
                        if comp >= 0.58 {
                            let prev2 = bestOfThree(r - 2, c - 1)
                            let cw = (tokenWeight(prevRT) + rw) * (0.4 + 0.9 * comp) + recencyBias
                            let s2 = prev2.score + cw
                            if s2 > bestM {
                                bestM = s2
                                bestMRef = prev2.matched + 2.0 * comp
                                bestMStart = (r == 2) ? (pos + c - 1) : prev2.start
                                bestMBack = (prev2.state << 3) | 3
                            }
                        }
                    }
                }

                // 1-to-2 compound match: ref[r-1] <-> stream[c-2] + stream[c-1]
                if c >= 2 && sim < 0.85 {
                    let stPrev = alignedWords[pos + c - 2].norm
                    let sameScript1to2 = (BilingualText.containsCJK(rt) == (BilingualText.containsCJK(stPrev) || BilingualText.containsCJK(st)))
                        && !(BilingualText.containsCJK(stPrev) != BilingualText.containsCJK(st))
                    guard sameScript1to2 else {
                        dpM[r][c] = bestM
                        matchedM[r][c] = bestMRef
                        startM[r][c] = bestMStart
                        backM[r][c] = bestMBack
                        continue
                    }
                    let stCombined = stPrev + st
                    let comp = compoundSim(stCombined, rt)
                    if comp >= 0.58 {
                        let prev2 = bestOfThree(r - 1, c - 2)
                        let cw = rw * (0.4 + 0.9 * comp) + recencyBias
                        let s2 = prev2.score + cw
                        if s2 > bestM {
                            bestM = s2
                            bestMRef = prev2.matched + comp
                            bestMStart = (r == 1) ? (pos + c - 2) : prev2.start
                            bestMBack = (prev2.state << 3) | 4
                        }
                    }
                }

                dpM[r][c] = bestM
                matchedM[r][c] = bestMRef
                startM[r][c] = bestMStart
                backM[r][c] = bestMBack
            }
        }

        func backtrackAlignedMap(endR: Int, endC: Int, endState: UInt8) -> [Int: Int] {
            var alignedMap: [Int: Int] = [:]
            var r = endR
            var c = endC
            var st = endState
            while r > 0 && c > 0 {
                let code: UInt8
                switch st {
                case 0: code = backM[r][c]
                case 1: code = backIR[r][c]
                default: code = backIS[r][c]
                }
                let prevState = code >> 3
                let op = code & 0x07
                switch op {
                case 0: // diag match (stream[pos+c-1] -> ref[r-1])
                    alignedMap[pos + c - 1] = r - 1
                    r -= 1; c -= 1; st = prevState
                case 1: // skipRef
                    r -= 1; st = prevState
                case 2: // skipStream (provably off-script insertion block -> MUTED!)
                    c -= 1; st = prevState
                case 3: // compound 2-to-1
                    alignedMap[pos + c - 1] = r - 1
                    r -= 2; c -= 1; st = prevState
                case 4: // compound 1-to-2
                    alignedMap[pos + c - 1] = r - 1
                    alignedMap[pos + c - 2] = r - 1
                    r -= 1; c -= 2; st = prevState
                default:
                    r -= 1; st = prevState
                }
            }
            return alignedMap
        }

        // Evaluate candidate end positions c in 1...W
        var bestResult: MatchResult?
        var bestEndR = R
        var bestEndC = W
        var bestEndState: UInt8 = 0
        var bestEval = negInf
        let minScore = allowBridgeOverride ? -100.0 : (R <= 2 ? 0.35 : 0.80)

        for c in 1...W {
            let b = bestOfThree(R, c)
            let lastWord = alignedWords[pos + c - 1]
            // Award boundaryBonus ONLY when the final script token R[R-1] was actually matched (M state == 0),
            // never when dpIR skipped it at a colon/sentence pause!
            let boundaryBonus = (b.state == 0 && (lastWord.endsSentence || lastWord.gapAfter >= 0.30)) ? 0.60 : 0.0
            let fullScore = b.score + boundaryBonus
            let sPos = max(pos, min(pos + c - 1, b.start))
            let matchedSpanLen = max(1, (pos + c) - sPos)
            let cov = min(1.0, b.matched / Double(R))
            let prec = min(1.0, b.matched / Double(matchedSpanLen))

            let passes = allowBridgeOverride
                ? (b.matched >= 1.0 && fullScore > bestEval)
                : (cov >= 0.48 && prec >= 0.42 && fullScore > minScore && fullScore > bestEval)

            if passes {
                bestEval = fullScore
                bestEndR = R
                bestEndC = c
                bestEndState = b.state
                bestResult = MatchResult(
                    startPos: sPos,
                    endPos: pos + c,
                    score: fullScore,
                    coverage: cov,
                    precision: prec,
                    isComplete: true,
                    alignedRefByStreamIndex: [:]
                )
            }
        }

        // Also check partial stumble starts (prefix of the line ending at a pause or restart)
        if bestResult == nil && !allowBridgeOverride && R >= 3 && W >= 2 {
            let maxPrefixR = min(R - 1, Int(ceil(Double(R) * 0.7)))
            if maxPrefixR >= 2 {
                for r in 2...maxPrefixR {
                    let maxC = min(W, r + 2)
                    guard maxC >= 2 else { continue }
                    for c in 2...maxC {
                        let lastWord = alignedWords[pos + c - 1]
                        let isNaturalRestartBoundary = lastWord.gapAfter >= 0.25
                            || lastWord.endsSentence
                            || (pos + c < alignedWords.count && tokenFuzzySim(alignedWords[pos + c].norm, refTokens[0]) >= 0.72)
                        guard isNaturalRestartBoundary else { continue }

                        let b = bestOfThree(r, c)
                        let score = b.score + (lastWord.gapAfter >= 0.25 ? 0.35 : 0.0)
                        let sPos = max(pos, min(pos + c - 1, b.start))
                        let matchedSpanLen = max(1, (pos + c) - sPos)
                        let cov = min(1.0, b.matched / Double(R))
                        let prec = min(1.0, b.matched / Double(matchedSpanLen))
                        let prefixCov = min(1.0, b.matched / Double(r))

                        if b.matched >= 1.8 && cov >= 0.25 && prec >= 0.62 && prefixCov >= 0.65 && score > 0.9 {
                            if score > bestEval {
                                bestEval = score
                                bestEndR = r
                                bestEndC = c
                                bestEndState = b.state
                                bestResult = MatchResult(
                                    startPos: sPos,
                                    endPos: pos + c,
                                    score: score,
                                    coverage: cov,
                                    precision: prec,
                                    isComplete: false,
                                    alignedRefByStreamIndex: [:]
                                )
                            }
                        }
                    }
                }
            }
        }

        if let res = bestResult {
            let alignedMap = backtrackAlignedMap(endR: bestEndR, endC: bestEndC, endState: bestEndState)
            return MatchResult(
                startPos: res.startPos,
                endPos: res.endPos,
                score: res.score,
                coverage: res.coverage,
                precision: res.precision,
                isComplete: res.isComplete,
                alignedRefByStreamIndex: alignedMap
            )
        }
        return nil
    }

    /// Public Gotoh script-alignment audit helper reusing the exact production DP.
    /// Returns aligned ref index per word, contiguous unaligned extra word spans, and dropped script spans.
    public static func alignTokensToScript(
        words: [WordToken],
        refTokens: [String]
    ) -> (alignedRefByWordIndex: [Int: Int], unalignedSpans: [String], missingRefSpans: [String]) {
        guard !words.isEmpty, !refTokens.isEmpty else {
            return ([:], words.isEmpty ? [] : [BilingualText.joinTokensForDisplay(words.map(\.text))], refTokens.isEmpty ? [] : [refTokens.joined(separator: " ")])
        }
        let fakeSeg = ASRSegment(startTime: words.first!.startTime, endTime: words.last!.endTime, text: "", words: words)
        let (_, alignedWords) = buildWordStream(from: [fakeSeg], excludedIntervals: [])
        guard let m = matchLineAt(
            pos: 0,
            alignedWords: alignedWords,
            refTokens: refTokens,
            lineFlatIdx: 0,
            tokenWeight: { _ in 1.0 },
            maxWindowOverride: alignedWords.count,
            allowBridgeOverride: true
        ) else {
            return ([:], [BilingualText.joinTokensForDisplay(words.map(\.text))], [refTokens.joined(separator: " ")])
        }

        var alignedByWord: [Int: Int] = [:]
        var matchedRefSet = Set<Int>()
        for (sIdx, rIdx) in m.alignedRefByStreamIndex {
            let wIdx = alignedWords[sIdx].wordTokenIndex
            alignedByWord[wIdx] = max(alignedByWord[wIdx] ?? rIdx, rIdx)
            matchedRefSet.insert(rIdx)
        }

        var unalignedSpans: [String] = []
        var curExtra: [String] = []
        for wi in words.indices {
            if alignedByWord[wi] == nil {
                curExtra.append(words[wi].text)
            } else if !curExtra.isEmpty {
                unalignedSpans.append(curExtra.joined(separator: " "))
                curExtra.removeAll()
            }
        }
        if !curExtra.isEmpty { unalignedSpans.append(curExtra.joined(separator: " ")) }

        var missingRefSpans: [String] = []
        var curMiss: [String] = []
        for ri in refTokens.indices {
            if !matchedRefSet.contains(ri) {
                curMiss.append(refTokens[ri])
            } else if !curMiss.isEmpty {
                missingRefSpans.append(curMiss.joined(separator: " "))
                curMiss.removeAll()
            }
        }
        if !curMiss.isEmpty { missingRefSpans.append(curMiss.joined(separator: " ")) }

        return (alignedByWord, unalignedSpans, missingRefSpans)
    }

    // MARK: - Fuzzy Bilingual Token Similarity

    public static func tokenFuzzySim(_ a: String, _ b: String) -> Double {
        if a == b { return 1.0 }
        guard !a.isEmpty, !b.isEmpty else { return 0.0 }

        // Single CJK character: exact match only
        if a.count == 1 && b.count == 1,
           let sa = a.unicodeScalars.first, let sb = b.unicodeScalars.first,
           BilingualText.isCJK(sa) || BilingualText.isCJK(sb) {
            return 0.0
        }

        // Common English contractions / minor variants
        if (a == "i'd" && b == "id") || (b == "i'd" && a == "id") { return 0.95 }
        if (a == "we're" && b == "were") || (b == "we're" && a == "were") { return 0.90 }

        let maxLen = max(a.count, b.count)
        guard maxLen >= 3 else { return 0.0 }

        let dist = levenshtein(Array(a), Array(b))
        let sim = 1.0 - Double(dist) / Double(maxLen)
        if sim >= 0.60 {
            return sim
        }

        // Light plural / suffix tolerance (question <-> questions, word <-> words)
        if a.count >= 4 && b.count >= 4 && (a + "s" == b || b + "s" == a || a + "es" == b || b + "es" == a) {
            return 0.88
        }

        return 0.0
    }

    private static func compoundSim(_ a: String, _ b: String) -> Double {
        if a == b { return 1.0 }
        let maxLen = max(a.count, b.count)
        guard maxLen >= 5 else { return 0.0 }
        let dist = levenshtein(Array(a), Array(b))
        return max(0.0, 1.0 - Double(dist) / Double(maxLen))
    }

    private static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                let cost = (a[i - 1] == b[j - 1]) ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,
                    curr[j - 1] + 1,
                    prev[j - 1] + cost
                )
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    // MARK: - Freeform (Scriptless) Mode

    private static func alignFreeform(
        project: inout Project,
        sessionId: UUID,
        segments: [ASRSegment]
    ) {
        let chapterId = project.chapters.first?.id ?? UUID()
        var lines: [ScriptLine] = []

        for seg in segments {
            let take = Take(
                sessionId: sessionId,
                startTime: seg.startTime,
                endTime: seg.endTime,
                transcript: seg.text,
                words: seg.words
            )
            let tokens = BilingualText.tokenize(seg.text)

            if let lastIdx = lines.indices.last {
                let prevTokens = BilingualText.tokenize(lines[lastIdx].text)
                let sim = similarityScore(utterance: tokens, reference: prevTokens)
                if sim >= 0.55 {
                    lines[lastIdx].takes.append(take)
                    lines[lastIdx].selectedTakeId = take.id
                    if tokens.count >= prevTokens.count {
                        lines[lastIdx].text = seg.text
                        lines[lastIdx].spokenText = seg.text
                    }
                    continue
                }
            }

            lines.append(ScriptLine(
                chapterId: chapterId,
                text: seg.text,
                spokenText: seg.text,
                isAdLib: false,
                takes: [take],
                selectedTakeId: take.id
            ))
        }

        // Keep sentences from other recordings, and join re-recorded takes to the sentence they belong to.
        var others: [ScriptLine] = []
        for var line in project.chapters.flatMap(\.lines) {
            line.takes.removeAll { $0.sessionId == sessionId }
            guard !line.takes.isEmpty else { continue }
            let tokens = BilingualText.tokenize(line.spokenText)
            if line.takes.allSatisfy(\.isLineRecorded),
               let match = lines.firstIndex(where: {
                   similarityScore(utterance: BilingualText.tokenize($0.spokenText), reference: tokens) >= 0.55
               }) {
                lines[match].takes += line.takes
                lines[match].selectedTakeId = line.takes.last?.id
            } else {
                line.chapterId = chapterId
                if !line.takes.contains(where: { $0.id == line.selectedTakeId }) { line.selectedTakeId = line.takes.last?.id }
                others.append(line)
            }
        }
        let order = Dictionary(project.sessions.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        func position(_ line: ScriptLine) -> Int { line.takes.first.flatMap { order[$0.sessionId] } ?? Int.max }
        let all = (others + lines).enumerated()
            .sorted { (position($0.element), $0.offset) < (position($1.element), $1.offset) }
            .map(\.element)

        project.chapters = [Chapter(id: chapterId, title: "自由录音", lines: all)]
    }

    // MARK: - Shared Similarity & Take Selection Helpers

    /// Computes similarity in [0, 1] combining fuzzy token overlap (F1) and LCS ratio.
    public static func similarityScore(utterance: [String], reference: [String]) -> Double {
        guard !utterance.isEmpty, !reference.isEmpty else { return 0 }

        var usedRef = [Bool](repeating: false, count: reference.count)
        var matchedWeight = 0.0
        for u in utterance {
            var bestJ: Int?
            var bestS = 0.0
            for (j, r) in reference.enumerated() where !usedRef[j] {
                let s = tokenFuzzySim(u, r)
                if s > bestS {
                    bestS = s
                    bestJ = j
                }
            }
            if let j = bestJ, bestS >= 0.60 {
                usedRef[j] = true
                matchedWeight += bestS
            }
        }
        if matchedWeight <= 0 { return 0 }

        let precision = min(1.0, matchedWeight / Double(utterance.count))
        let recall = min(1.0, matchedWeight / Double(reference.count))
        let f1 = (precision + recall) > 0 ? (2.0 * precision * recall / (precision + recall)) : 0

        let lcsLen = lcsLength(utterance, reference)
        let lcsRatio = Double(lcsLen) / Double(max(utterance.count, reference.count))

        return min(1.0, 0.60 * f1 + 0.40 * lcsRatio)
    }

    private static func lcsLength(_ a: [String], _ b: [String]) -> Int {
        let x = a.count > 80 ? Array(a.prefix(80)) : a
        let y = b.count > 80 ? Array(b.prefix(80)) : b
        if x.isEmpty || y.isEmpty { return 0 }
        var prev = [Int](repeating: 0, count: y.count + 1)
        var curr = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            for j in 1...y.count {
                if tokenFuzzySim(x[i - 1], y[j - 1]) >= 0.65 {
                    curr[j] = prev[j - 1] + 1
                } else {
                    curr[j] = max(prev[j], curr[j - 1])
                }
            }
            swap(&prev, &curr)
            for j in 0...y.count { curr[j] = 0 }
        }
        return prev[y.count]
    }

    /// Public helper returning `(coverage, precision, stutters)` of `utterance` vs `reference`.
    public static func alignmentCompliance(utterance: [String], reference: [String]) -> (coverage: Double, precision: Double, stutters: Int) {
        guard !reference.isEmpty else { return (1.0, 1.0, countStutters(utterance)) }
        guard !utterance.isEmpty else { return (0.0, 0.0, 0) }
        var used = [Bool](repeating: false, count: utterance.count)
        var hit = 0.0
        for r in reference {
            var bestJ: Int?
            var bestS = 0.0
            for (j, u) in utterance.enumerated() where !used[j] {
                let s = tokenFuzzySim(u, r)
                if s > bestS {
                    bestS = s
                    bestJ = j
                }
            }
            if let j = bestJ, bestS >= 0.60 {
                used[j] = true
                hit += bestS
            }
        }
        let cov = min(1.0, hit / Double(reference.count))
        let prec = min(1.0, hit / Double(utterance.count))
        return (cov, prec, countStutters(utterance))
    }

    /// Simple adjacent repeat counter used strictly as a take-ranking tie-breaker.
    public static func countStutters(_ tokens: [String]) -> Int {
        guard tokens.count >= 2 else { return 0 }
        var count = 0
        var i = 0
        while i < tokens.count {
            var matchedK = 0
            let maxK = min(4, (tokens.count - i) / 2)
            if maxK >= 1 {
                for k in stride(from: maxK, through: 1, by: -1) {
                    var ok = true
                    for d in 0..<k where tokenFuzzySim(tokens[i + d], tokens[i + k + d]) < 0.78 {
                        ok = false
                        break
                    }
                    if ok {
                        matchedK = k
                        break
                    }
                }
            }
            if matchedK > 0 {
                count += 1
                i += matchedK
            } else {
                i += 1
            }
        }
        return count
    }

    /// Script-first in-memory CTC gap recovery across unmatched or low-coverage lines (no duration cap!).
    /// Searches the exact chronological window `[prevLine.trimEnd, nextLine.trimStart]` using Gotoh DP.
    private static func recoverMissingLinesFromCTC(
        project: inout Project,
        sessionId: UUID,
        stream: [AlignedWord],
        wordTokens: [WordToken]
    ) {
        guard !stream.isEmpty else { return }
        struct Coord { let ci: Int; let li: Int }
        var coords: [Coord] = []
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                let l = project.chapters[ci].lines[li]
                if !l.isNoteOnly && !l.isAdLib { coords.append(Coord(ci: ci, li: li)) }
            }
        }
        guard !coords.isEmpty else { return }

        let unitWeight: (String) -> Double = { _ in 1.0 }

        for idx in coords.indices {
            let c = coords[idx]
            var line = project.chapters[c.ci].lines[c.li]
            let refTokens = BilingualText.tokenize(line.spokenText)
            guard !refTokens.isEmpty else { continue }

            let oldCov: Double
            let oldMissingCJK: Bool
            if let t = line.selectedTake {
                if t.isStarred { continue }
                let covered = coveredRefIndices(of: t, refTokens: refTokens)
                let compCov = alignmentCompliance(utterance: BilingualText.tokenize(t.effectiveTranscript), reference: refTokens).coverage
                oldCov = max(compCov, Double(covered.count) / Double(refTokens.count))
                oldMissingCJK = refTokens.indices.contains { BilingualText.containsCJK(refTokens[$0]) && !covered.contains($0) }
            } else {
                oldCov = 0
                oldMissingCJK = false
            }
            guard line.selectedTake == nil || oldCov < 0.72 || oldMissingCJK else { continue }

            // Find nearest matched predecessor & successor
            var prevEnd = 0.0
            if idx > 0 {
                for p in stride(from: idx - 1, through: 0, by: -1) {
                    if let t = project.chapters[coords[p].ci].lines[coords[p].li].selectedTake {
                        prevEnd = max(0.0, t.trimEnd - 0.35)
                        break
                    }
                }
            }
            var nextStart = Double.greatestFiniteMagnitude
            if idx + 1 < coords.count {
                for n in (idx + 1)..<coords.count {
                    if let t = project.chapters[coords[n].ci].lines[coords[n].li].selectedTake {
                        nextStart = t.trimStart - 0.01
                        break
                    }
                }
            }
            guard nextStart > prevEnd + 0.30 else { continue }

            let winIndices = stream.indices.filter { stream[$0].startTime >= prevEnd && stream[$0].endTime <= nextStart }
            guard let lo = winIndices.first, let hi = winIndices.last else { continue }
            let slice = Array(stream[lo...hi])

            var bestTake: Take?
            var bestCov = oldCov
            let minRecoverCov = refTokens.count <= 7 ? 0.55 : 0.65
            let minRecoverPrec = refTokens.count <= 7 ? 0.45 : 0.50
            var p = 0
            while p < slice.count {
                if let m = matchLineAt(pos: p, alignedWords: slice, refTokens: refTokens, lineFlatIdx: 0, tokenWeight: unitWeight),
                   m.coverage >= 0.52 {
                    let sAligned = Array(slice[m.startPos..<m.endPos])
                    var sWords = extractUniqueWordTokens(from: sAligned, wordTokens: wordTokens)
                    var localMap: [Int: Int] = [:]
                    for (gi, ri) in m.alignedRefByStreamIndex {
                        let rel = gi - m.startPos
                        if rel >= 0 && rel < sAligned.count { localMap[rel] = ri }
                    }
                    let recNextRaw = m.endPos < slice.count ? slice[m.endPos].startTime : nil
                    let (ts, te) = applyStumbleMuting(
                        sliceAligned: sAligned,
                        sliceWords: &sWords,
                        alignedRefByLocalIndex: localMap,
                        refCount: refTokens.count,
                        fallbackStart: max(prevEnd, sAligned.first!.startTime - 0.05),
                        fallbackEnd: min(nextStart, sAligned.last!.endTime + 0.14),
                        nextRawWordStart: recNextRaw
                    )
                    let eff = BilingualText.joinTokensForDisplay(sWords.filter { !$0.isMuted }.map(\.text))
                    let comp = alignmentCompliance(utterance: BilingualText.tokenize(eff), reference: refTokens)
                    let mappedCov = Double(Set(sWords.filter { !$0.isMuted }.compactMap(\.matchedRefIndex)).count) / Double(refTokens.count)
                    let effCov = max(comp.coverage, mappedCov)
                    if effCov >= minRecoverCov && comp.precision >= minRecoverPrec && (line.selectedTake == nil || effCov >= bestCov + 0.05) {
                        bestCov = effCov
                        bestTake = Take(
                            sessionId: sessionId,
                            startTime: sAligned.first!.startTime,
                            endTime: sAligned.last!.endTime,
                            trimStart: max(prevEnd, ts),
                            trimEnd: min(nextStart, te),
                            hardMaxEnd: recNextRaw.map { $0 - 0.02 },
                            transcript: eff,
                            words: sWords
                        )
                    }
                    p = max(p + 1, m.endPos)
                    continue
                }
                p += 1
            }

            if let recovered = bestTake {
                line.takes.append(recovered)
                line.selectedTakeId = recovered.id
                project.chapters[c.ci].lines[c.li] = line
            }
        }
    }

    /// Scrubs a single selected take using literal non-autoregressive CTC tokens (SenseVoiceSmall)
    /// aligned via pure Gotoh affine-gap DP: keeps ONLY reference-matched words (tagging `matchedRefIndex`),
    /// mutes every off-script/repeat insertion block, and anchors boundaries strictly to the script.
    public static func scrubTakeWithCTC(
        take: inout Take,
        spokenText: String,
        ctcWords: [WordToken],
        hardPrevEnd: Double,
        hardNextStart: Double
    ) {
        guard !take.isMultiSpan else { return }
        let refTokens = BilingualText.tokenize(spokenText)
        guard !refTokens.isEmpty, !ctcWords.isEmpty else { return }

        let loBound = max(hardPrevEnd, take.trimStart - 0.15)
        let hiBound = min(hardNextStart, take.trimEnd + 0.90)
        guard hiBound > loBound + 0.10 else { return }

        var ctcSlice = ctcWords.filter { w in
            let mid = (w.startTime + w.endTime) * 0.5
            return mid >= loBound && mid <= hiBound
        }.map { w -> WordToken in
            var c = w
            c.isMuted = false
            c.matchedRefIndex = nil
            return c
        }
        guard ctcSlice.count >= 2 else { return }

        let fakeSeg = ASRSegment(
            startTime: ctcSlice.first!.startTime,
            endTime: ctcSlice.last!.endTime,
            text: BilingualText.joinTokensForDisplay(ctcSlice.map(\.text)),
            words: ctcSlice
        )
        let (_, alignedWords) = buildWordStream(from: [fakeSeg], excludedIntervals: [])
        guard !alignedWords.isEmpty else { return }

        let unitWeight: (String) -> Double = { _ in 1.0 }
        guard let match = matchLineAt(
            pos: 0,
            alignedWords: alignedWords,
            refTokens: refTokens,
            lineFlatIdx: 0,
            tokenWeight: unitWeight,
            maxWindowOverride: alignedWords.count,
            allowBridgeOverride: true
        ), match.coverage >= 0.68 else { return }

        // Find the first raw CTC word strictly after the matched window to prevent end-padding bleed
        let rawEndLimit: Double? = {
            guard let maxMatchedStream = match.alignedRefByStreamIndex.keys.max(),
                  maxMatchedStream + 1 < alignedWords.count else {
                return ctcWords.first { $0.startTime >= hiBound - 0.01 }?.startTime
            }
            return alignedWords[maxMatchedStream + 1].startTime
        }()
        let (ts, te) = applyStumbleMuting(
            sliceAligned: alignedWords,
            sliceWords: &ctcSlice,
            alignedRefByLocalIndex: match.alignedRefByStreamIndex,
            refCount: refTokens.count,
            fallbackStart: take.trimStart,
            fallbackEnd: take.trimEnd,
            nextRawWordStart: rawEndLimit
        )

        let keptCTC = ctcSlice.filter { !$0.isMuted }
        guard !keptCTC.isEmpty else { return }

        // Monotonic completeness guard: NEVER let CTC drop Whisper-recovered CJK or edge script tokens!
        let oldCovered = coveredRefIndices(of: take, refTokens: refTokens)
        let newCovered = Set(keptCTC.compactMap(\.matchedRefIndex).filter { $0 >= 0 && $0 < refTokens.count })
        let cjkIndices = Set(refTokens.indices.filter { BilingualText.containsCJK(refTokens[$0]) })
        let oldCJKHits = oldCovered.intersection(cjkIndices).count
        let newCJKHits = newCovered.intersection(cjkIndices).count
        let losesFirst = oldCovered.contains(0) && !newCovered.contains(0)
        let losesLast = oldCovered.contains(refTokens.count - 1) && !newCovered.contains(refTokens.count - 1)
        if newCJKHits < oldCJKHits || losesFirst || losesLast {
            return
        }

        // Keep exact CTC-grounded start/end bounded strictly within neighboring lines
        let scrubbedStart = max(hardPrevEnd, min(hiBound - 0.08, ts))
        let scrubbedEnd = min(hardNextStart, max(scrubbedStart + 0.08, te))
        take.words = ctcSlice
        take.trimStart = scrubbedStart
        take.trimEnd = scrubbedEnd
        if let rawEndLimit {
            let cap = rawEndLimit - 0.02
            if let existing = take.hardMaxEnd {
                take.hardMaxEnd = min(existing, cap)
            } else {
                take.hardMaxEnd = cap
            }
        }
        take.startTime = min(take.startTime, scrubbedStart)
        take.endTime = max(take.endTime, scrubbedEnd)
        take.transcript = BilingualText.joinTokensForDisplay(keptCTC.map(\.text))
    }

    public static func scrubProjectTakesWithCTC(
        in project: inout Project,
        sessionId: UUID,
        ctcWords: [WordToken]
    ) {
        guard !ctcWords.isEmpty else { return }
        struct SelRef { let ci: Int; let li: Int; let ti: Int; let start: Double; let end: Double }
        var refs: [SelRef] = []
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                let line = project.chapters[ci].lines[li]
                guard !line.isExcluded, !line.isNoteOnly, !line.isAdLib,
                      let selId = line.selectedTake?.id,
                      let ti = line.takes.firstIndex(where: { $0.id == selId }),
                      line.takes[ti].sessionId == sessionId else { continue }
                let t = line.takes[ti]
                refs.append(SelRef(ci: ci, li: li, ti: ti, start: t.trimStart, end: t.trimEnd))
            }
        }
        guard !refs.isEmpty else { return }
        refs.sort { $0.start < $1.start }

        for i in refs.indices {
            let ref = refs[i]
            let prevEnd = (i > 0) ? (project.chapters[refs[i - 1].ci].lines[refs[i - 1].li].takes[refs[i - 1].ti].trimEnd + 0.01) : 0.0
            let nextStart = (i + 1 < refs.count) ? (refs[i + 1].start - 0.01) : Double.greatestFiniteMagnitude
            let spoken = project.chapters[ref.ci].lines[ref.li].spokenText
            var take = project.chapters[ref.ci].lines[ref.li].takes[ref.ti]
            guard !take.isStarred else { continue }
            scrubTakeWithCTC(
                take: &take,
                spokenText: spoken,
                ctcWords: ctcWords,
                hardPrevEnd: prevEnd,
                hardNextStart: nextStart
            )
            project.chapters[ref.ci].lines[ref.li].takes[ref.ti] = take
        }
    }

    /// Fuses primary (Whisper DTW) and secondary (SenseVoiceSmall CTC) ASR streams:
    /// 1. Filters Whisper hallucination segments (>1.5s, >=4 words) with zero SenseVoice acoustic activity.
    /// 2. Injects SenseVoice CJK/speech runs missing from Whisper (e.g. code-switched Chinese dropped by `-l auto`).
    /// 3. Boosts confidence of Whisper words corroborated by SenseVoice within +/- 0.45s.
    public static func fuseASRStreams(primary: [ASRSegment], secondary: [ASRSegment]) -> [ASRSegment] {
        guard !secondary.isEmpty else { return primary }
        guard !primary.isEmpty else { return secondary }

        let svWords = secondary.flatMap(\.words).sorted { $0.startTime < $1.startTime }
        var keptPrimary: [ASRSegment] = []
        keptPrimary.reserveCapacity(primary.count)

        for seg in primary {
            let dur = seg.endTime - seg.startTime
            let overlappingSV = svWords.filter { $0.endTime >= seg.startTime - 0.30 && $0.startTime <= seg.endTime + 0.30 }
            // Anti-hallucination filter: long Whisper segment with zero CTC speech detected
            if dur >= 1.5 && seg.words.count >= 4 && overlappingSV.isEmpty {
                continue
            }

            var updatedWords = seg.words
            for wi in updatedWords.indices {
                let w = updatedWords[wi]
                let norm = BilingualText.tokenize(w.text).first ?? w.text.lowercased()
                let corroborated = overlappingSV.contains { sv in
                    sv.endTime >= w.startTime - 0.45 && sv.startTime <= w.endTime + 0.45
                        && tokenFuzzySim(norm, BilingualText.tokenize(sv.text).first ?? sv.text.lowercased()) >= 0.65
                }
                if corroborated {
                    updatedWords[wi].confidence = max(w.confidence, 0.95)
                }
            }
            var copy = seg
            copy.words = updatedWords
            keptPrimary.append(copy)
        }

        // Recover SenseVoice CJK or speech islands completely absent from Whisper
        let primaryWords = keptPrimary.flatMap(\.words).sorted { $0.startTime < $1.startTime }
        var injectedWords: [WordToken] = []
        for sv in svWords {
            let hasNearbyPrimary = primaryWords.contains { pw in
                pw.endTime >= sv.startTime - 0.18 && pw.startTime <= sv.endTime + 0.18
            }
            if !hasNearbyPrimary {
                injectedWords.append(sv)
                continue
            }
            // Specifically recover CJK characters dropped by Whisper inside English-dominant audio
            if BilingualText.containsCJK(sv.text) {
                let hasNearbyPrimaryCJK = primaryWords.contains { pw in
                    BilingualText.containsCJK(pw.text)
                        && pw.endTime >= sv.startTime - 0.35
                        && pw.startTime <= sv.endTime + 0.35
                }
                if !hasNearbyPrimaryCJK {
                    injectedWords.append(sv)
                }
            }
        }

        guard !injectedWords.isEmpty else { return keptPrimary }

        // Group injected words into contiguous ASRSegments (split on >= 0.50s gap)
        injectedWords.sort { $0.startTime < $1.startTime }
        var groups: [[WordToken]] = []
        for w in injectedWords {
            if var last = groups.last, let prev = last.last, w.startTime - prev.endTime < 0.50 {
                last.append(w)
                groups[groups.count - 1] = last
            } else {
                groups.append([w])
            }
        }
        for grp in groups where !grp.isEmpty {
            keptPrimary.append(ASRSegment(
                startTime: grp.first!.startTime,
                endTime: max(grp.first!.startTime + 0.05, grp.last!.endTime),
                text: BilingualText.joinTokensForDisplay(grp.map(\.text)),
                words: grp
            ))
        }
        keptPrimary.sort { $0.startTime < $1.startTime }
        return keptPrimary
    }

    /// Splits a sentence on general punctuation into 2–3 clauses of >= 3 tokens each.
    private static func splitIntoClauses(_ text: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",—:;?!.，。：；？！")
        // Only punctuation followed by a non-digit separates clauses: keep "3.5" and "1,000" whole
        let protected = text.replacingOccurrences(of: #"(?<=[0-9])[.](?=[0-9])"#, with: "\u{E000}", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=[0-9]),(?=[0-9]{3})"#, with: "\u{E001}", options: .regularExpression)
        let rawParts = protected.components(separatedBy: separators)
            .map { $0.replacingOccurrences(of: "\u{E000}", with: ".").replacingOccurrences(of: "\u{E001}", with: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !BilingualText.tokenize($0).isEmpty }
        guard rawParts.count >= 2 else { return [] }

        // Merge tiny fragments (< 2 tokens) into neighboring clause
        var merged: [String] = []
        for part in rawParts {
            let count = BilingualText.tokenize(part).count
            if let last = merged.last, BilingualText.tokenize(last).count < 2 {
                merged[merged.count - 1] = last + " " + part
            } else if count < 2, let _ = merged.last {
                merged[merged.count - 1] += " " + part
            } else {
                merged.append(part)
            }
        }
        guard merged.count >= 2 && merged.count <= 3 else { return [] }
        guard merged.allSatisfy({ BilingualText.tokenize($0).count >= 2 }) else { return [] }
        return merged
    }

    /// For any line whose best single take fails strict quality (or is missing), tries to assemble
    /// a clean chronological multi-span Take by matching punctuation-split clauses across both ASR streams.
    private static func assembleClauseSplicedTakes(
        project: inout Project,
        sessionId: UUID,
        primaryStream: [AlignedWord],
        primaryWordTokens: [WordToken],
        secondaryASRSegments: [ASRSegment]?
    ) {
        let secPair: ([WordToken], [AlignedWord])? = secondaryASRSegments.flatMap { segs in
            guard !segs.isEmpty else { return nil }
            return buildWordStream(from: segs, excludedIntervals: [])
        }
        let unitWeight: (String) -> Double = { _ in 1.0 }

        struct Coord { let ci: Int; let li: Int }
        var coords: [Coord] = []
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                let l = project.chapters[ci].lines[li]
                if !l.isNoteOnly && !l.isAdLib { coords.append(Coord(ci: ci, li: li)) }
            }
        }

        func findLastCleanMatch(
            tokens: [String],
            winStart: Double,
            winEnd: Double,
            stream: [AlignedWord],
            wordTokens: [WordToken]
        ) -> (start: Double, end: Double, words: [WordToken], cov: Double, prec: Double, nextRawStart: Double?)? {
            guard !tokens.isEmpty, winEnd > winStart + 0.25 else { return nil }
            let indices = stream.indices.filter { stream[$0].startTime >= winStart && stream[$0].endTime <= winEnd }
            guard let lo = indices.first, let hi = indices.last else { return nil }
            let slice = Array(stream[lo...hi])
            var best: (start: Double, end: Double, words: [WordToken], cov: Double, prec: Double, nextRawStart: Double?)?

            var p = 0
            while p < slice.count {
                if let m = matchLineAt(pos: p, alignedWords: slice, refTokens: tokens, lineFlatIdx: 0, tokenWeight: unitWeight) {
                    if m.isComplete && m.coverage >= 0.80 && m.precision >= 0.78 {
                        let sAligned = Array(slice[m.startPos..<m.endPos])
                        var sWords = extractUniqueWordTokens(from: sAligned, wordTokens: wordTokens)
                        var localAligned: [Int: Int] = [:]
                        for (gi, ri) in m.alignedRefByStreamIndex {
                            let r = gi - m.startPos
                            if r >= 0 && r < sAligned.count { localAligned[r] = ri }
                        }
                        let spNextRaw = m.endPos < slice.count ? slice[m.endPos].startTime : nil
                        let (ts, te) = applyStumbleMuting(
                            sliceAligned: sAligned,
                            sliceWords: &sWords,
                            alignedRefByLocalIndex: localAligned,
                            refCount: tokens.count,
                            fallbackStart: sAligned.first!.startTime,
                            fallbackEnd: sAligned.last!.endTime,
                            nextRawWordStart: spNextRaw
                        )
                        let keptToks = BilingualText.tokenize(BilingualText.joinTokensForDisplay(sWords.filter { !$0.isMuted }.map(\.text)))
                        let comp = alignmentCompliance(utterance: keptToks, reference: tokens)
                        if comp.coverage >= 0.80 && comp.precision >= 0.78 && comp.stutters == 0 {
                            best = (ts, te, sWords, comp.coverage, comp.precision, spNextRaw)
                        }
                        p = max(p + 1, m.endPos)
                        continue
                    }
                }
                p += 1
            }
            return best
        }

        for (idx, c) in coords.enumerated() {
            var line = project.chapters[c.ci].lines[c.li]
            let refTokens = BilingualText.tokenize(line.spokenText)
            guard refTokens.count >= 6 else { continue }

            let oldF1: Double
            let needsSplice: Bool
            if let t = line.selectedTake {
                if t.isStarred { continue }
                let hyp = BilingualText.tokenize(t.effectiveTranscript)
                let comp = alignmentCompliance(utterance: hyp, reference: refTokens)
                let covered = coveredRefIndices(of: t, refTokens: refTokens)
                let missingEdge = !covered.contains(0) || !covered.contains(refTokens.count - 1)
                let missingCJK = refTokens.indices.contains { BilingualText.containsCJK(refTokens[$0]) && !covered.contains($0) }
                oldF1 = (comp.coverage + comp.precision) > 0 ? (2 * comp.coverage * comp.precision / (comp.coverage + comp.precision)) : 0
                needsSplice = (comp.coverage < 0.85 || comp.precision < 0.82 || comp.stutters > 0 || missingEdge || missingCJK)
            } else {
                oldF1 = 0
                needsSplice = true
            }
            guard needsSplice else { continue }

            let clauses = splitIntoClauses(line.spokenText)
            guard clauses.count >= 2 else { continue }

            let prevEnd = (idx > 0) ? (project.chapters[coords[idx - 1].ci].lines[coords[idx - 1].li].selectedTake?.trimEnd ?? 0) : 0
            let nextStart = (idx + 1 < coords.count) ? (project.chapters[coords[idx + 1].ci].lines[coords[idx + 1].li].selectedTake?.trimStart ?? Double.greatestFiniteMagnitude) : Double.greatestFiniteMagnitude
            guard nextStart > prevEnd + 0.8 else { continue }

            var cursor = prevEnd + 0.02
            var matchedSpans: [AudioSpan] = []
            var matchedWords: [WordToken] = []
            var lastNextRawStart: Double?
            var allOk = true

            for clause in clauses {
                let cToks = BilingualText.tokenize(clause)
                var hit = findLastCleanMatch(tokens: cToks, winStart: cursor, winEnd: nextStart - 0.02, stream: primaryStream, wordTokens: primaryWordTokens)
                if hit == nil, let secPair {
                    hit = findLastCleanMatch(tokens: cToks, winStart: cursor, winEnd: nextStart - 0.02, stream: secPair.1, wordTokens: secPair.0)
                }
                guard let found = hit else {
                    allOk = false
                    break
                }
                matchedSpans.append(AudioSpan(
                    startTime: found.start,
                    endTime: found.end,
                    pauseAfterMs: 0
                ))
                matchedWords.append(contentsOf: found.words)
                lastNextRawStart = found.nextRawStart
                cursor = max(cursor, found.end - 0.05)
            }

            guard allOk, matchedSpans.count == clauses.count else { continue }
            // Check if spans are actually separated (if virtually contiguous, keep as single span)
            let transcript = BilingualText.joinTokensForDisplay(matchedWords.filter { !$0.isMuted }.map(\.text))
            let newComp = alignmentCompliance(utterance: BilingualText.tokenize(transcript), reference: refTokens)
            let newF1 = (newComp.coverage + newComp.precision) > 0 ? (2 * newComp.coverage * newComp.precision / (newComp.coverage + newComp.precision)) : 0
            guard newF1 > oldF1 + 0.06 else { continue }

            let overallStart = matchedSpans.first!.startTime
            let overallEnd = matchedSpans.last!.endTime
            let splicedTake = Take(
                sessionId: sessionId,
                startTime: overallStart,
                endTime: overallEnd,
                trimStart: overallStart,
                trimEnd: overallEnd,
                hardMaxEnd: lastNextRawStart.map { $0 - 0.02 },
                spans: matchedSpans,
                transcript: transcript,
                words: matchedWords
            )
            line.takes.append(splicedTake)
            line.selectedTakeId = splicedTake.id
            project.chapters[c.ci].lines[c.li] = line
        }
    }

    /// Strictly enforces non-overlapping chronological spans across selected takes in a session.
    public static func enforceNonOverlappingMonotonicSpans(in project: inout Project, sessionId: UUID) {
        struct Ref { let ci: Int; let li: Int; let ti: Int; let start: Double; let end: Double }
        var refs: [Ref] = []
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                let line = project.chapters[ci].lines[li]
                guard !line.isExcluded, !line.isNoteOnly, !line.isAdLib,
                      let selId = line.selectedTakeId,
                      let ti = line.takes.firstIndex(where: { $0.id == selId }),
                      line.takes[ti].sessionId == sessionId else { continue }
                let t = line.takes[ti]
                refs.append(Ref(ci: ci, li: li, ti: ti, start: t.trimStart, end: t.trimEnd))
            }
        }
        guard refs.count >= 2 else { return }
        refs.sort { $0.start < $1.start }

        for i in 1..<refs.count {
            let prev = refs[i - 1]
            let cur = refs[i]
            var prevTake = project.chapters[prev.ci].lines[prev.li].takes[prev.ti]
            var curTake = project.chapters[cur.ci].lines[cur.li].takes[cur.ti]

            if prevTake.trimEnd > curTake.trimStart + 0.01 {
                let mid = (prevTake.trimEnd + curTake.trimStart) * 0.5
                let newPrevEnd = max(prevTake.trimStart + 0.08, mid - 0.005)
                let newCurStart = min(curTake.trimEnd - 0.08, mid + 0.005)

                prevTake.trimEnd = newPrevEnd
                if !prevTake.spans.isEmpty {
                    let lastIdx = prevTake.spans.count - 1
                    prevTake.spans[lastIdx].endTime = min(prevTake.spans[lastIdx].endTime, newPrevEnd)
                }
                curTake.trimStart = newCurStart
                if !curTake.spans.isEmpty {
                    curTake.spans[0].startTime = max(curTake.spans[0].startTime, newCurStart)
                }
                project.chapters[prev.ci].lines[prev.li].takes[prev.ti] = prevTake
                project.chapters[cur.ci].lines[cur.li].takes[cur.ti] = curTake
            }
        }
    }

    static func chooseDefaultTakeId(for line: ScriptLine) -> UUID? {
        guard !line.takes.isEmpty else { return nil }
        // Priority 1: last starred take
        if let starred = line.takes.last(where: { $0.isStarred }) {
            return starred.id
        }
        let refTokens = BilingualText.tokenize(line.spokenText)
        let expectedDur = max(2.2, Double(refTokens.count) * 0.62)
        if !refTokens.isEmpty, line.takes.count > 1 {
            let cjkIndices = Set(refTokens.indices.filter { BilingualText.containsCJK(refTokens[$0]) })
            struct ScoredTake {
                let take: Take
                let cov: Double
                let prec: Double
                let stutters: Int
                let isCleanPace: Bool
                let missingCJKCount: Int
                let hasFirst: Bool
                let hasLast: Bool
                var rank: Double {
                    let edgePenalty = (hasFirst ? 0.0 : 0.15) + (hasLast ? 0.0 : 0.15)
                    let cjkPenalty = 0.15 * Double(missingCJKCount)
                    return cov * 0.55 + prec * 0.45 - 0.12 * Double(stutters) - edgePenalty - cjkPenalty
                }
            }

            let scored: [ScoredTake] = line.takes.map { t in
                let toks = BilingualText.tokenize(t.effectiveTranscript)
                let comp = alignmentCompliance(utterance: toks, reference: refTokens)
                let covered = coveredRefIndices(of: t, refTokens: refTokens)
                let effectiveCov = max(comp.coverage, Double(covered.count) / Double(refTokens.count))
                let missingCJKCount = cjkIndices.subtracting(covered).count
                var hasHugeGap = false
                for i in t.words.indices.dropFirst() {
                    if t.words[i].startTime - t.words[i - 1].endTime > 2.5 {
                        hasHugeGap = true
                        break
                    }
                }
                let isCleanPace = (t.duration <= expectedDur * 1.45) && !hasHugeGap
                return ScoredTake(
                    take: t,
                    cov: effectiveCov,
                    prec: comp.precision,
                    stutters: comp.stutters,
                    isCleanPace: isCleanPace,
                    missingCJKCount: missingCJKCount,
                    hasFirst: covered.contains(0),
                    hasLast: covered.contains(refTokens.count - 1)
                )
            }

            // Priority 2: last strictly clean whole take (must preserve all CJK & edge tokens)
            if let lastClean = scored.last(where: { $0.cov >= 0.88 && $0.prec >= 0.88 && $0.stutters == 0 && $0.isCleanPace && $0.missingCJKCount == 0 && $0.hasFirst && $0.hasLast }) {
                return lastClean.take.id
            }

            // Priority 3: highest combined rank (coverage + precision - stutter/edge/CJK penalty), latest on ties
            return scored.enumerated().max { lhs, rhs in
                let (a, b) = (lhs.element, rhs.element)
                if abs(a.rank - b.rank) >= 0.04 { return a.rank < b.rank }
                if a.stutters != b.stutters { return a.stutters > b.stutters }
                return lhs.offset < rhs.offset
            }?.element.take.id
        }
        return line.takes.last?.id
    }

    static func buildExcludedIntervals(events: [RecordingEvent]) -> [(Double, Double)] {
        var intervals: [(Double, Double)] = []
        var muteStart: Double?
        var pauseStart: Double?

        for ev in events {
            switch ev.kind {
            case .lookupMuteStart:
                muteStart = ev.timestamp
            case .lookupMuteEnd:
                if let s = muteStart {
                    intervals.append((s, max(s, ev.timestamp)))
                    muteStart = nil
                }
            case .pause:
                pauseStart = ev.timestamp
            case .resume:
                if let s = pauseStart {
                    intervals.append((s, max(s, ev.timestamp)))
                    pauseStart = nil
                }
            default:
                break
            }
        }
        return intervals
    }

    private static func isMostlyInside(start: Double, end: Double, intervals: [(Double, Double)]) -> Bool {
        let dur = max(0.01, end - start)
        var overlap = 0.0
        for (a, b) in intervals {
            let os = max(start, a)
            let oe = min(end, b)
            if oe > os { overlap += (oe - os) }
        }
        return (overlap / dur) >= 0.6
    }

    private static func activeFocusedLineId(at time: Double, events: [RecordingEvent]) -> UUID? {
        var active: UUID?
        for ev in events {
            if ev.timestamp > time { break }
            switch ev.kind {
            case .lineFocus(let id), .retake(let id):
                active = id
            default:
                break
            }
        }
        return active
    }

    private static func isTakeStarred(
        segStart: Double,
        segEnd: Double,
        targetLineId: UUID,
        events: [RecordingEvent]
    ) -> Bool {
        for ev in events {
            guard case .starLast(let starredLineId) = ev.kind else { continue }
            guard starredLineId == targetLineId else { continue }
            if ev.timestamp >= segStart && ev.timestamp <= segEnd + 4.0 {
                return true
            }
        }
        return false
    }
}
