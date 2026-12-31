import Foundation

/// General Pass 2 Script-Conditioned Precision Refiner (Batched Single-Load Edition).
/// Groups Pass 2A gap clips and Pass 2B suspect clips by language (`"zh"` vs `"en"`) and executes
/// each group in ONE `whisper-cli` invocation (<= 4 total model loads instead of 40–60).
public enum ScriptConditionedRefiner {
    public struct RefinementStats: Sendable {
        public var gapsAttempted: Int = 0
        public var gapsRecoveredLines: Int = 0
        public var takesRefined: Int = 0
        public var newlyMutedWords: Int = 0
    }

    /// Refines each session against its own audio. Takes from different sessions share the same time axis, so a line
    /// must only ever be checked against the recording its take came from.
    public static func refineProject(
        _ project: inout Project,
        tools: BundledTools? = nil,
        secondaryBySession: [UUID: [ASRSegment]],
        cache: RecognitionCache? = nil,
        sessionURLProvider: (RecordingSession) -> URL,
        progress: (@Sendable (String, Double) -> Void)? = nil
    ) async {
        // Unmatched lines are looked for in the session of the matched line before them (or the first one after).
        var sessionByLine: [UUID: UUID] = [:]
        var current = project.promptLines.lazy.compactMap(\.selectedTake).first?.sessionId ?? project.sessions.first?.id
        for line in project.promptLines {
            if let take = line.selectedTake {
                current = take.sessionId
                if take.isLineRecorded { continue } // already confined to its own pass
            }
            sessionByLine[line.id] = current
        }

        let sessions = project.sessions.filter { s in sessionByLine.values.contains(s.id) }
        for (i, session) in sessions.enumerated() {
            if Task.isCancelled { return }
            var part = project
            part.sessions = [session]
            for ci in part.chapters.indices {
                part.chapters[ci].lines.removeAll { sessionByLine[$0.id] != session.id }
            }
            _ = await refineSession(
                &part,
                tools: tools,
                secondaryASRSegments: secondaryBySession[session.id],
                cache: cache,
                sessionURLProvider: sessionURLProvider,
                progress: { text, frac in progress?(text, (Double(i) + frac) / Double(sessions.count)) }
            )
            for line in part.allLines {
                project.updateLine(line.id) { $0 = line }
            }
        }
    }

    /// Refines a project whose takes all come from its single session.
    public static func refineSession(
        _ project: inout Project,
        tools: BundledTools? = nil,
        secondaryASRSegments: [ASRSegment]? = nil,
        cache: RecognitionCache? = nil,
        sessionURLProvider: (RecordingSession) -> URL,
        progress: ((String, Double) -> Void)? = nil
    ) async -> RefinementStats {
        var stats = RefinementStats()
        guard project.mode == .scripted,
              let resolved = tools ?? BundledTools.locate(),
              let primarySession = project.sessions.first else {
            return stats
        }

        let sessionURL = sessionURLProvider(primarySession)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miarec_pass2_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wav16URL = tempDir.appendingPathComponent("session16k.wav")
        guard (try? AudioResampler.resampleTo16kMonoWAV(inputURL: sessionURL, outputURL: wav16URL)) != nil,
              let audio16 = try? AudioDSP.readMonoFloatSamples(from: wav16URL),
              !audio16.samples.isEmpty else {
            return stats
        }

        let sr = audio16.sampleRate
        let totalDur = audio16.duration
        let asr = WhisperASRService()

        func recognize(_ clips: [URL], language: String, prompt: String) async throws -> [[ASRSegment]] {
            let hashes = clips.compactMap(RecognitionCache.contentHash)
            let key = RecognitionCache.key(["whisper-batch", language, prompt] + hashes, model: resolved.whisperModelURL)
            if hashes.count == clips.count, let known = cache?.load([[ASRSegment]].self, key: key), known.count == clips.count {
                return known
            }
            let results = try await asr.transcribeBatch(
                wav16kURLs: clips, language: language, prompt: prompt, enableDTW: false, tools: resolved
            )
            let complete = results.compactMap { $0 }
            if complete.count == clips.count, hashes.count == clips.count { cache?.save(complete, key: key) }
            return results.map { $0 ?? [] }
        }

        struct LineCoord {
            let ci: Int
            let li: Int
        }
        var coords: [LineCoord] = []
        for ci in project.chapters.indices {
            for li in project.chapters[ci].lines.indices {
                let line = project.chapters[ci].lines[li]
                if !line.isNoteOnly && !line.isAdLib {
                    coords.append(LineCoord(ci: ci, li: li))
                }
            }
        }
        guard !coords.isEmpty else { return stats }

        func lineAt(_ idx: Int) -> ScriptLine {
            let c = coords[idx]
            return project.chapters[c.ci].lines[c.li]
        }

        func compliance(of line: ScriptLine) -> (coverage: Double, precision: Double, stutters: Int) {
            guard let take = line.selectedTake else { return (0, 0, 0) }
            let ref = BilingualText.tokenize(line.spokenText)
            let hyp = BilingualText.tokenize(take.effectiveTranscript)
            guard !ref.isEmpty, !hyp.isEmpty else { return (0, 0, 0) }
            return ScriptAligner.alignmentCompliance(utterance: hyp, reference: ref)
        }

        func tokenCoverage(of line: ScriptLine) -> Double {
            guard let take = line.selectedTake else { return 0 }
            let ref = BilingualText.tokenize(line.spokenText)
            let hyp = BilingualText.tokenize(take.effectiveTranscript)
            guard !ref.isEmpty, !hyp.isEmpty else { return 0 }
            return ScriptAligner.similarityScore(utterance: hyp, reference: ref)
        }

        let secondaryWords = (secondaryASRSegments ?? []).flatMap(\.words).sorted { $0.startTime < $1.startTime }

        func buildBatchPrompt(lang: String, jobPrompts: [String]) -> String {
            let uniquePrompts = Array(Set(jobPrompts))
            guard lang == "zh" else {
                return String(uniquePrompts.joined(separator: " ").prefix(200))
            }
            // Pack EVERY unique CJK character/run first so Whisper's 200-char prompt never truncates them!
            var seenCJK = Set<String>()
            var cjkRuns: [String] = []
            for text in uniquePrompts {
                var run = ""
                for sc in text.unicodeScalars {
                    if BilingualText.isCJK(sc) {
                        run.unicodeScalars.append(sc)
                    } else if !run.isEmpty {
                        if seenCJK.insert(run).inserted { cjkRuns.append(run) }
                        run = ""
                    }
                }
                if !run.isEmpty && seenCJK.insert(run).inserted { cjkRuns.append(run) }
            }
            let cjkPrefix = cjkRuns.joined(separator: " ")
            let rest = uniquePrompts.joined(separator: " ")
            if cjkPrefix.isEmpty { return String(rest.prefix(200)) }
            let combined = cjkPrefix + " | " + rest
            return String(combined.prefix(200))
        }

        func writeClip(start: Double, end: Double, name: String) -> (url: URL, actualStart: Double)? {
            let sIdx = max(0, min(audio16.samples.count, Int(start * sr)))
            let eIdx = max(sIdx, min(audio16.samples.count, Int(end * sr)))
            guard eIdx - sIdx >= Int(sr * 0.35) else { return nil }
            let slice = Array(audio16.samples[sIdx..<eIdx])
            let clipURL = tempDir.appendingPathComponent(name)
            guard (try? AudioDSP.writeMonoWAV(samples: slice, sampleRate: sr, to: clipURL, bitDepth: 16)) != nil else {
                return nil
            }
            return (clipURL, Double(sIdx) / sr)
        }

        // --- Pass 2A: Gap Recovery (Batched by language!) ---
        struct GapJob {
            let loIdx: Int
            let hiIdx: Int
            let winStart: Double
            let winEnd: Double
            let actualStart: Double
            let clipURL: URL
            let lang: String
            let prompt: String
        }

        var idx = 0
        var gapJobsByLang: [String: [GapJob]] = [:]
        var runCounter = 0

        while idx < coords.count {
            let l = lineAt(idx)
            let comp = compliance(of: l)
            if l.selectedTake == nil || comp.coverage < 0.72 || comp.precision < 0.68 {
                var j = idx
                while j < coords.count {
                    let lj = lineAt(j)
                    let cj = compliance(of: lj)
                    if lj.selectedTake == nil || cj.coverage < 0.72 || cj.precision < 0.68 {
                        j += 1
                    } else {
                        break
                    }
                }
                let loIdx = idx
                let hiIdx = j - 1
                idx = j

                let prevBound = (loIdx > 0) ? (lineAt(loIdx - 1).selectedTake?.trimEnd ?? 0) : 0
                let nextBound = (hiIdx + 1 < coords.count) ? (lineAt(hiIdx + 1).selectedTake?.trimStart ?? totalDur) : totalDur
                let winStart = max(0, prevBound + 0.02)
                let winEnd = min(totalDur, max(winStart, nextBound - 0.02))
                guard winEnd - winStart >= 0.45, winEnd - winStart <= 90.0 else { continue }

                var promptParts: [String] = []
                if loIdx > 0 { promptParts.append(lineAt(loIdx - 1).spokenText) }
                var hasCJK = false
                for k in loIdx...hiIdx {
                    let text = lineAt(k).spokenText
                    promptParts.append(text)
                    if BilingualText.containsCJK(text) { hasCJK = true }
                }
                if hiIdx + 1 < coords.count { promptParts.append(lineAt(hiIdx + 1).spokenText) }
                let prompt = String(promptParts.joined(separator: " ").prefix(200))
                let lang = hasCJK ? "zh" : "en"

                guard let clip = writeClip(start: winStart, end: winEnd, name: "gap_\(runCounter).wav") else { continue }
                runCounter += 1
                gapJobsByLang[lang, default: []].append(GapJob(
                    loIdx: loIdx, hiIdx: hiIdx,
                    winStart: winStart, winEnd: winEnd,
                    actualStart: clip.actualStart, clipURL: clip.url,
                    lang: lang, prompt: prompt
                ))
            } else {
                idx += 1
            }
        }

        for lang in ["zh", "en"] {
            guard let jobs = gapJobsByLang[lang], !jobs.isEmpty else { continue }
            stats.gapsAttempted += jobs.count
            progress?("批量补全未匹配段落 (\(lang.uppercased()), \(jobs.count) 段)…", lang == "zh" ? 0.15 : 0.35)

            let combinedPrompt = buildBatchPrompt(lang: lang, jobPrompts: jobs.map(\.prompt))
            guard let batchResults = try? await recognize(jobs.map(\.clipURL), language: lang, prompt: combinedPrompt) else { continue }

            for (job, rawSegs) in zip(jobs, batchResults) where !rawSegs.isEmpty {
                let shiftedSegs = rawSegs.map { seg in
                    ASRSegment(
                        startTime: seg.startTime + job.actualStart,
                        endTime: seg.endTime + job.actualStart,
                        text: seg.text,
                        words: seg.words.map { w in
                            WordToken(
                                text: w.text,
                                startTime: w.startTime + job.actualStart,
                                endTime: w.endTime + job.actualStart,
                                confidence: w.confidence,
                                isMuted: false,
                                followedBySentenceBreak: w.followedBySentenceBreak
                            )
                        }
                    )
                }

                let miniChId = UUID()
                var miniLines: [ScriptLine] = []
                for k in job.loIdx...job.hiIdx {
                    let orig = lineAt(k)
                    miniLines.append(ScriptLine(id: orig.id, chapterId: miniChId, text: orig.text, spokenText: orig.spokenText))
                }
                var miniProject = Project(
                    title: "gap",
                    mode: .scripted,
                    chapters: [Chapter(id: miniChId, title: "gap", lines: miniLines)],
                    sessions: [primarySession]
                )
                let miniSV = secondaryASRSegments?.filter { $0.endTime >= job.winStart - 0.1 && $0.startTime <= job.winEnd + 0.1 }
                ScriptAligner.alignSession(
                    project: &miniProject,
                    sessionId: primarySession.id,
                    asrSegments: shiftedSegs,
                    secondaryASRSegments: miniSV
                )

                for mLine in miniProject.chapters[0].lines where !mLine.isAdLib {
                    guard let newTake = mLine.selectedTake else { continue }
                    guard let targetCoord = coords.first(where: { project.chapters[$0.ci].lines[$0.li].id == mLine.id }) else { continue }
                    let origLine = project.chapters[targetCoord.ci].lines[targetCoord.li]
                    let oldCov = tokenCoverage(of: origLine)
                    var testLine = origLine
                    testLine.takes.append(newTake)
                    testLine.selectedTakeId = newTake.id
                    let newCov = tokenCoverage(of: testLine)
                    if origLine.selectedTake == nil || newCov > oldCov + 0.08 {
                        project.chapters[targetCoord.ci].lines[targetCoord.li] = testLine
                        stats.gapsRecoveredLines += 1
                    }
                }
            }
        }

        // --- Pass 2B: Script-Conditioned Cleaning for Suspect Takes (Batched by language!) ---
        struct SuspectJob {
            let coordIdx: Int
            let takeIdx: Int
            let prevEnd: Double
            let nextStart: Double
            let actualStart: Double
            let clipURL: URL
            let lang: String
            let prompt: String
        }

        let allSelectedBounds: [(id: UUID, start: Double, end: Double)] = coords.compactMap { c in
            guard let t = project.chapters[c.ci].lines[c.li].selectedTake else { return nil }
            return (t.id, t.trimStart, t.trimEnd)
        }.sorted { $0.start < $1.start }

        var suspectJobsByLang: [String: [SuspectJob]] = [:]
        var sCounter = 0

        for (i, c) in coords.enumerated() {
            let line = project.chapters[c.ci].lines[c.li]
            guard let origTake = line.selectedTake,
                  let tIdx = line.takes.firstIndex(where: { $0.id == origTake.id }),
                  origTake.duration <= 28.0 else { continue }

            let refTokens = BilingualText.tokenize(line.spokenText)
            let expectedDur = max(2.8, Double(refTokens.count) * 0.62)
            let comp = compliance(of: line)
            let covered = ScriptAligner.coveredRefIndices(of: origTake, refTokens: refTokens)
            let missingFirst = !refTokens.isEmpty && !covered.contains(0)
            let missingLast = !refTokens.isEmpty && !covered.contains(refTokens.count - 1)
            let missingCJK = refTokens.indices.contains { BilingualText.containsCJK(refTokens[$0]) && !covered.contains($0) }
            let isBloated = origTake.duration > expectedDur * 1.50
            let isStuttered = comp.stutters > 0 && origTake.duration > expectedDur * 1.45
            let isLowCompliance = (comp.coverage < 0.72 || comp.precision < 0.72) && origTake.duration >= 1.2
            guard isBloated || isStuttered || isLowCompliance || missingFirst || missingLast || missingCJK else { continue }

            let prevEnd = allSelectedBounds.last(where: { $0.id != origTake.id && $0.end <= origTake.trimStart + 0.05 })?.end ?? 0
            let nextStart = allSelectedBounds.first(where: { $0.id != origTake.id && $0.start >= origTake.trimEnd - 0.05 })?.start ?? totalDur
            let leadPad = missingFirst ? 0.90 : 0.08
            let tailPad = missingLast ? 0.90 : 0.12
            let clipStart = max(prevEnd + 0.02, max(0, origTake.trimStart - leadPad))
            let clipEnd = min(nextStart - 0.02, min(totalDur, origTake.trimEnd + tailPad))
            guard clipEnd - clipStart >= 0.6, clipEnd - clipStart <= 30.0 else { continue }

            guard let clip = writeClip(start: clipStart, end: clipEnd, name: "suspect_\(sCounter).wav") else { continue }
            sCounter += 1

            let cjkCount = line.spokenText.unicodeScalars.filter(BilingualText.isCJK).count
            let lang = cjkCount > 0 ? "zh" : "en"

            suspectJobsByLang[lang, default: []].append(SuspectJob(
                coordIdx: i, takeIdx: tIdx,
                prevEnd: prevEnd, nextStart: nextStart,
                actualStart: clip.actualStart, clipURL: clip.url,
                lang: lang, prompt: String(line.spokenText.prefix(180))
            ))
        }

        for lang in ["zh", "en"] {
            guard let jobs = suspectJobsByLang[lang], !jobs.isEmpty else { continue }
            progress?("批量精修可疑重录句 (\(lang.uppercased()), \(jobs.count) 句)…", lang == "zh" ? 0.60 : 0.85)

            // Provide compact shared vocabulary hint for the batch (single model load for the entire batch!)
            let batchPrompt = buildBatchPrompt(lang: lang, jobPrompts: jobs.map(\.prompt))

            guard let batchResults = try? await recognize(jobs.map(\.clipURL), language: lang, prompt: batchPrompt) else { continue }

            for (job, rawSegs) in zip(jobs, batchResults) {
                let c = coords[job.coordIdx]
                let line = project.chapters[c.ci].lines[c.li]
                let origTake = line.takes[job.takeIdx]

                var newWords: [WordToken] = []
                for seg in rawSegs {
                    for w in seg.words {
                        newWords.append(WordToken(
                            text: w.text,
                            startTime: w.startTime + job.actualStart,
                            endTime: w.endTime + job.actualStart,
                            confidence: w.confidence,
                            isMuted: false,
                            followedBySentenceBreak: w.followedBySentenceBreak
                        ))
                    }
                }
                guard !newWords.isEmpty else {
                    var fallback = origTake
                    ScriptAligner.refineTakeWordMuting(take: &fallback, spokenText: line.spokenText)
                    project.chapters[c.ci].lines[c.li].takes[job.takeIdx] = fallback
                    continue
                }

                var candidate = origTake
                candidate.words = newWords
                candidate.startTime = max(job.prevEnd + 0.01, min(origTake.startTime, newWords.first!.startTime))
                candidate.endTime = min(job.nextStart - 0.01, max(origTake.endTime, newWords.last!.endTime))
                ScriptAligner.refineTakeWordMuting(take: &candidate, spokenText: line.spokenText)

                // Cross-check unmuted non-script tokens against SenseVoice CTC when available
                // NEVER mute a token that already aligned to a script slot (`matchedRefIndex != nil`).
                if !secondaryWords.isEmpty {
                    let refToks = BilingualText.tokenize(line.spokenText)
                    for wi in candidate.words.indices where !candidate.words[wi].isMuted {
                        let w = candidate.words[wi]
                        if w.matchedRefIndex != nil { continue }
                        guard let norm = BilingualText.tokenize(w.text).first else { continue }
                        let inScript = refToks.contains { ScriptAligner.tokenFuzzySim(norm, $0) >= 0.65 }
                        if !inScript {
                            let inSV = secondaryWords.contains { sv in
                                sv.endTime >= w.startTime - 0.35 && sv.startTime <= w.endTime + 0.35
                                    && ScriptAligner.tokenFuzzySim(norm, BilingualText.tokenize(sv.text).first ?? sv.text.lowercased()) >= 0.65
                            }
                            if !inSV {
                                candidate.words[wi].isMuted = true
                            }
                        }
                    }
                    let eff = BilingualText.joinTokensForDisplay(candidate.words.filter { !$0.isMuted }.map(\.text))
                    if !eff.isEmpty { candidate.transcript = eff }
                }

                candidate.trimStart = max(job.prevEnd + 0.01, candidate.trimStart)
                candidate.trimEnd = min(job.nextStart - 0.01, max(candidate.trimStart + 0.08, candidate.trimEnd))

                let refToks = BilingualText.tokenize(line.spokenText)
                let oldCovered = ScriptAligner.coveredRefIndices(of: origTake, refTokens: refToks)
                let newCovered = ScriptAligner.coveredRefIndices(of: candidate, refTokens: refToks)
                let cjkIndices = Set(refToks.indices.filter { BilingualText.containsCJK(refToks[$0]) })
                let oldCJK = oldCovered.intersection(cjkIndices).count
                let newCJK = newCovered.intersection(cjkIndices).count
                let fixedFirst = !refToks.isEmpty && !oldCovered.contains(0) && newCovered.contains(0)
                let fixedLast = !refToks.isEmpty && !oldCovered.contains(refToks.count - 1) && newCovered.contains(refToks.count - 1)
                let lostFirst = !refToks.isEmpty && oldCovered.contains(0) && !newCovered.contains(0)
                let lostLast = !refToks.isEmpty && oldCovered.contains(refToks.count - 1) && !newCovered.contains(refToks.count - 1)

                let oldCov = tokenCoverage(of: line)
                let newCov = ScriptAligner.similarityScore(
                    utterance: BilingualText.tokenize(candidate.effectiveTranscript),
                    reference: refToks
                )
                let oldMuted = origTake.words.filter(\.isMuted).count
                let newMuted = candidate.words.filter(\.isMuted).count

                let improvesCompleteness = (newCJK > oldCJK) || fixedFirst || fixedLast
                let preservesCompleteness = (newCJK >= oldCJK) && !lostFirst && !lostLast

                if preservesCompleteness && (improvesCompleteness || (newCov >= oldCov - 0.04 && (newMuted >= oldMuted || newCov > oldCov + 0.04))) {
                    candidate.spans = []
                    if !secondaryWords.isEmpty, let lastKept = candidate.words.last(where: { !$0.isMuted }) {
                        let lastKeptNorm = BilingualText.tokenize(lastKept.text).first ?? lastKept.text.lowercased()
                        if let nextSV = secondaryWords.first(where: { sv in
                            sv.startTime >= lastKept.startTime + 0.05
                                && sv.startTime >= lastKept.endTime - 0.05
                                && ScriptAligner.tokenFuzzySim(lastKeptNorm, BilingualText.tokenize(sv.text).first ?? sv.text.lowercased()) < 0.72
                        }) {
                            let svCap = nextSV.startTime - 0.02
                            if let existing = origTake.hardMaxEnd {
                                candidate.hardMaxEnd = min(existing, svCap)
                            } else {
                                candidate.hardMaxEnd = svCap
                            }
                        } else {
                            candidate.hardMaxEnd = origTake.hardMaxEnd
                        }
                    } else {
                        candidate.hardMaxEnd = origTake.hardMaxEnd
                    }
                    project.chapters[c.ci].lines[c.li].takes[job.takeIdx] = candidate
                    stats.takesRefined += 1
                    stats.newlyMutedWords += max(0, newMuted - oldMuted)
                } else {
                    var fallback = origTake
                    ScriptAligner.refineTakeWordMuting(take: &fallback, spokenText: line.spokenText)
                    project.chapters[c.ci].lines[c.li].takes[job.takeIdx] = fallback
                }
            }
        }

        // Run literal CTC stutter & boundary scrubber again after Pass 2 so Whisper
        // can NEVER re-introduce a smoothed-over repeat or drifted word boundary.
        if !secondaryWords.isEmpty {
            ScriptAligner.scrubProjectTakesWithCTC(in: &project, sessionId: primarySession.id, ctcWords: secondaryWords)
        }
        ScriptAligner.enforceNonOverlappingMonotonicSpans(in: &project, sessionId: primarySession.id)
        return stats
    }
}
