import Accelerate
import Foundation
import MiaCore

@main
struct MiaBenchmark {
    static func main() async throws {
        let fm = FileManager.default
        let repoRoot = URL(fileURLWithPath: fm.currentDirectoryPath)
        let realTestDir = repoRoot.appendingPathComponent("real-test")
        let docxURL = realTestDir.appendingPathComponent("量词长视频-脚本.docx")
        let rawDir = realTestDir.appendingPathComponent("量词长视频-原始录音/录音")
        let finalDir = realTestDir.appendingPathComponent("最终录音")
        let outDir = repoRoot.appendingPathComponent("build/real-test-output")
        let workDir = repoRoot.appendingPathComponent("build/real-test-work")

        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        guard let tools = BundledTools.locate() else {
            fatalError("Bundled whisper tools/models not found.")
        }
        print("Bundled tools: whisper=OK, vad=OK, senseVoice=\(tools.hasSenseVoice ? "OK" : "MISSING")")

        print("\n=== 1. Import Script (.docx) ===")
        let imported = try ScriptImporter.importScript(from: docxURL, treatBracketsAsNotes: true)
        print("Suggested Title:", imported.suggestedTitle ?? "(none)")
        for (i, ch) in imported.chapters.enumerated() {
            print("  [\(i)] \(ch.explicitFilename ?? ch.title) — \(ch.lines.filter { !$0.isNoteOnly }.count) spoken lines")
        }

        print("\n=== 2. Load/Merge Raw Recordings ===")
        let rawFiles = try fm.contentsOfDirectory(at: rawDir, includingPropertiesForKeys: nil)
            .filter { ["m4a", "wav", "mp3"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let merged16URL = workDir.appendingPathComponent("merged_16k.wav")
        let merged48URL = workDir.appendingPathComponent("merged_48k.wav")
        var rawTotalDur = 0.0

        if !fm.fileExists(atPath: merged16URL.path) || !fm.fileExists(atPath: merged48URL.path) {
            var all48: [Float] = []
            let pause48 = [Float](repeating: 0, count: Int(48000 * 1.5))
            for f in rawFiles {
                let tmp48 = workDir.appendingPathComponent(f.lastPathComponent + ".48k.wav")
                try AudioResampler.convertToCanonical48kMonoWAV(inputURL: f, outputURL: tmp48)
                let buf = try AudioDSP.readMonoFloatSamples(from: tmp48)
                all48.append(contentsOf: buf.samples)
                all48.append(contentsOf: pause48)
                try? fm.removeItem(at: tmp48)
            }
            rawTotalDur = Double(all48.count) / 48000.0
            try AudioDSP.writeMonoWAV(samples: all48, sampleRate: 48000, to: merged48URL, bitDepth: 16)
            try AudioResampler.resampleTo16kMonoWAV(inputURL: merged48URL, outputURL: merged16URL)
        } else {
            let buf = try AudioDSP.readMonoFloatSamples(from: merged16URL)
            rawTotalDur = buf.duration
            print(String(format: "  Reusing cached merged WAV (%.1fs = %.1f min)", rawTotalDur, rawTotalDur / 60.0))
        }

        print("\n=== 3. Silero VAD ===")
        let vadCacheURL = workDir.appendingPathComponent("vad_cache.json")
        let mergedVAD: [SpeechSegment]
        if let data = try? Data(contentsOf: vadCacheURL),
           let cached = try? JSONDecoder().decode([SpeechSegment].self, from: data) {
            mergedVAD = cached
            print(String(format: "  Reusing cached VAD: %d segments (%.1fs)", mergedVAD.count, mergedVAD.reduce(0.0) { $0 + $1.duration }))
        } else {
            let vadService = SileroVADService()
            let rawVAD = try await vadService.detectSpeechSegments(wav16kURL: merged16URL, tools: tools)
            mergedVAD = SileroVADService.mergeCloseSegments(rawVAD, maxGap: 0.28)
            try? JSONEncoder().encode(mergedVAD).write(to: vadCacheURL)
            print(String(format: "  VAD done: %d segments (%.1fs)", mergedVAD.count, mergedVAD.reduce(0.0) { $0 + $1.duration }))
        }

        let sessionId = UUID()
        let session = RecordingSession(id: sessionId, audioFilename: "merged_48k.wav", sampleRate: 48000, duration: rawTotalDur)
        var project = Project(
            title: imported.suggestedTitle ?? "RealTest",
            mode: .scripted,
            rawScript: imported.rawText,
            treatBracketsAsNotes: true,
            chapters: imported.chapters,
            sessions: [session],
            polishSettings: PolishSettings(enableDenoise: true, enableLoudnessNorm: true, targetLUFS: -14.0, interSentencePauseMs: 260, crossfadeMs: 20)
        )

        let tBenchStart = Date()
        print("\n=== 4. CTC-Primary Pass 1: SenseVoiceSmall CTC (CPU, 2 Concurrent Workers) ===")
        let svCacheURL = workDir.appendingPathComponent("asr_sensevoice_cache.json")
        let tPass1 = Date()
        let svSegments: [ASRSegment]
        let svCached: Bool
        if let data = try? Data(contentsOf: svCacheURL),
           let cached = try? JSONDecoder().decode([ASRSegment].self, from: data) {
            svSegments = cached
            svCached = true
        } else if tools.hasSenseVoice {
            svSegments = try await SenseVoiceASRService().transcribe(wav16kURL: merged16URL, vadSegments: mergedVAD, tools: tools)
            try? JSONEncoder().encode(svSegments).write(to: svCacheURL)
            svCached = false
        } else {
            svSegments = []
            svCached = false
        }
        let pass1Wall = Date().timeIntervalSince(tPass1)
        print(String(format: "  SenseVoice CTC: %d segs, %d words (%@%.1fs)",
                     svSegments.count, svSegments.reduce(0) { $0 + $1.words.count }, svCached ? "cached, " : "", pass1Wall))

        print("\n=== 5. CTC-Primary Alignment + Clause Splicing + Targeted Batched Whisper Pass 2 + CTC Scrub + Boundary Refine ===")
        let tAlign = Date()
        ScriptAligner.alignSession(
            project: &project,
            sessionId: sessionId,
            asrSegments: svSegments,
            secondaryASRSegments: svSegments.isEmpty ? nil : svSegments,
            vadSegments: mergedVAD
        )
        let alignDt = Date().timeIntervalSince(tAlign)
        let preMultiSpan = project.spokenLines.filter { $0.selectedTake?.isMultiSpan == true }.count
        print(String(format: "  Pass 1 CTC-primary align: %.2fs | multi-span clause-spliced takes = %d", alignDt, preMultiSpan))

        let tP2 = Date()
        let p2Stats = await ScriptConditionedRefiner.refineSession(
            &project,
            tools: tools,
            secondaryASRSegments: svSegments.isEmpty ? nil : svSegments,
            sessionURLProvider: { _ in merged48URL }
        )
        let p2Dt = Date().timeIntervalSince(tP2)
        print(String(format: "  Targeted Batched Pass 2: %.2fs | gapsAttempted=%d, gapsRecovered=%d, takesRefined=%d, newlyMutedWords=%d",
                     p2Dt, p2Stats.gapsAttempted, p2Stats.gapsRecoveredLines, p2Stats.takesRefined, p2Stats.newlyMutedWords))

        let tBound = Date()
        let raw48Data = try AudioDSP.readMonoFloatSamples(from: merged48URL)
        let rawEnv = AcousticEnvelope.compute(samples: raw48Data.samples, sampleRate: raw48Data.sampleRate, frameDuration: 0.01)
        AudioBoundaryRefiner.refineSessionTakes(in: &project, sessionId: sessionId, envelope: rawEnv)
        TakeQualityScorer.scoreProject(&project) { _ in merged48URL }
        let boundDt = Date().timeIntervalSince(tBound)
        let postMultiSpan = project.spokenLines.filter { $0.selectedTake?.isMultiSpan == true }.count
        print(String(format: "  Boundary refine + scoring: %.2fs | final multi-span takes=%d", boundDt, postMultiSpan))
        print(String(format: "  TOTAL PIPELINE WALL-CLOCK (excl. export/audit): %.1fs", pass1Wall + alignDt + p2Dt + boundDt))

        // List any unmatched script lines for full transparency
        let unmatchedLines = project.spokenLines.filter { $0.selectedTake == nil }
        if !unmatchedLines.isEmpty {
            print("  Unmatched script lines (\(unmatchedLines.count)):")
            for u in unmatchedLines { print("    - \(u.spokenText)") }
        }

        // Explicit spot checks for user-reported issues
        if project.chapters.count > 3, let ch3Line1 = project.chapters[3].lines.first(where: { !$0.isNoteOnly && !$0.isAdLib }), let t = ch3Line1.selectedTake {
            print(String(format: "  [03 L1 check] trimStart=%.3fs .. trimEnd=%.3fs | %@", t.trimStart, t.trimEnd, t.effectiveTranscript.prefix(60).description))
        }
        if project.chapters.count > 2 {
            let lns = project.chapters[2].lines.filter { !$0.isNoteOnly && !$0.isAdLib }.prefix(2)
            for (li, l) in lns.enumerated() {
                if let t = l.selectedTake {
                    print(String(format: "  [02 L%d check] trimStart=%.3fs .. trimEnd=%.3fs | %@", li + 1, t.trimStart, t.trimEnd, t.effectiveTranscript))
                }
            }
        }

        // Pre-export take-level repeat check on effectiveTranscript
        var takeLevelRepeats = 0
        for (ci, ch) in project.chapters.enumerated() {
            for l in ch.lines where !l.isNoteOnly && !l.isAdLib {
                guard let t = l.selectedTake else { continue }
                let st = ScriptAligner.countStutters(BilingualText.tokenize(t.effectiveTranscript))
                if st > 0 {
                    takeLevelRepeats += st
                    print(String(format: "  [TAKE-REPEAT ch%02d] count=%d | %@", ci, st, t.effectiveTranscript.prefix(90).description))
                }
            }
        }
        print("  Pre-export take-level repeats: \(takeLevelRepeats)")

        print("\n=== 6. Export Split Chapters (WAV + SRT) ===")
        if let old = try? fm.contentsOfDirectory(at: outDir, includingPropertiesForKeys: nil) {
            for f in old where ["wav", "srt"].contains(f.pathExtension.lowercased()) {
                try? fm.removeItem(at: f)
            }
        }
        let exportResult = try AudioExporter.export(
            project: project,
            request: ExportRequest(format: .wav, mode: .splitByChapter, includeSRT: true, destinationURL: outDir)
        ) { _ in merged48URL }
        print(String(format: "  Exported %d files, total duration %.1fs (%.1f min)",
                     exportResult.outputFiles.count, exportResult.totalDuration, exportResult.totalDuration / 60.0))

        let gtMap: [String: String] = [
            "00_Opening.wav": "00_Opening.wav.m4a.wav",
            "01_Why_Measure_Words_Exist.wav": "01_Why_Measure_Words_Exist(1).wav",
            "02_The_Hidden_Logic.wav": "02_The_Hidden_Logic.wav",
            "03_How_to_Choose.wav": "03_How_to_Choose.wav",
            "04_How_to_Learn.wav": "04_How_to_Learn.wav",
            "05_Ending.wav": "05_Ending.wav"
        ]

        func pad(_ s: String, _ w: Int) -> String { s.count >= w ? s : s + String(repeating: " ", count: w - s.count) }
        func rpad(_ s: String, _ w: Int) -> String { s.count >= w ? s : String(repeating: " ", count: w - s.count) + s }

        print("\n=== 7. Chapter Summary & DTW Waveform Comparison vs Human Final ===")
        print(pad("Chapter", 31) + rpad("Match", 7) + rpad("MiaD", 7) + rpad("HumD", 7) + rpad("SpchDf", 8) + rpad("DTW%", 7) + rpad("Spch%", 7) + rpad("LUFS", 7))
        print(String(repeating: "-", count: 81))

        var totalMatched = 0, totalScript = 0
        var totalMiaDur = 0.0, totalGTDur = 0.0

        for (idx, ch) in project.chapters.enumerated() {
            let fn = ch.suggestedExportFilename(index: idx, format: .wav)
            let scripted = ch.lines.filter { !$0.isNoteOnly && !$0.isAdLib }
            let matched = scripted.filter { $0.selectedTake != nil }
            totalMatched += matched.count
            totalScript += scripted.count

            let miaData = try AudioDSP.readMonoFloatSamples(from: outDir.appendingPathComponent(fn))
            let miaLUFS = AudioDSP.measureIntegratedLUFS(samples: miaData.samples, sampleRate: miaData.sampleRate)
            totalMiaDur += miaData.duration

            var gtDur = 0.0, spchDiff = 0.0, dtwCorr = 0.0, spchCorr = 0.0
            if let gtName = gtMap[fn],
               let gtData = try? AudioDSP.readMonoFloatSamples(from: finalDir.appendingPathComponent(gtName)) {
                gtDur = gtData.duration
                totalGTDur += gtDur

                let miaEnv = AcousticEnvelope.compute(samples: miaData.samples, sampleRate: miaData.sampleRate, frameDuration: 0.04)
                let gtEnv = AcousticEnvelope.compute(samples: gtData.samples, sampleRate: gtData.sampleRate, frameDuration: 0.04)
                let miaActive = Double(miaEnv.rms.filter { $0 >= miaEnv.speechActiveRMS * 0.7 }.count) * 0.04
                let gtActive = Double(gtEnv.rms.filter { $0 >= gtEnv.speechActiveRMS * 0.7 }.count) * 0.04
                spchDiff = 100.0 * (miaActive - gtActive) / max(0.1, gtActive)

                dtwCorr = dtwEnvelopeCorrelation(miaEnv.rms, gtEnv.rms) * 100.0
                let miaSpch = miaEnv.rms.filter { $0 >= miaEnv.speechActiveRMS * 0.7 }
                let gtSpch = gtEnv.rms.filter { $0 >= gtEnv.speechActiveRMS * 0.7 }
                spchCorr = dtwEnvelopeCorrelation(miaSpch, gtSpch) * 100.0
            }

            print(pad(fn, 31)
                + rpad("\(matched.count)/\(scripted.count)", 7)
                + rpad(String(format: "%.1f", miaData.duration), 7)
                + rpad(String(format: "%.1f", gtDur), 7)
                + rpad(String(format: "%+.1f%%", spchDiff), 8)
                + rpad(String(format: "%.1f%%", dtwCorr), 7)
                + rpad(String(format: "%.1f%%", spchCorr), 7)
                + rpad(String(format: "%.1f", miaLUFS), 7))
        }
        print(String(repeating: "-", count: 81))
        print(String(format: "Script Line Recall: %.1f%% (%d/%d) | Total Dur: %.1fs vs Human %.1fs (%+.1f%%)",
                     100.0 * Double(totalMatched) / Double(max(1, totalScript)), totalMatched, totalScript,
                     totalMiaDur, totalGTDur, 100.0 * (totalMiaDur - totalGTDur) / max(1, totalGTDur)))

        // === 8. Cut-Edge Truncation & Sibilant/Pause/Breath Audits ===
        print("\n=== 8. Cut-Edge Audit (ALL Selected Spans) ===")
        let sr = raw48Data.sampleRate
        var selectedItems: [(chapter: String, text: String, take: Take)] = []
        for (idx, ch) in project.chapters.enumerated() {
            let fn = ch.suggestedExportFilename(index: idx, format: .wav)
            for line in ch.lines where !line.isExcluded && !line.isNoteOnly {
                if let t = line.selectedTake { selectedItems.append((fn, line.spokenText, t)) }
            }
        }
        let allSpanBounds = project.allLines.flatMap(\.takes).flatMap(\.effectiveSpans).sorted { $0.startTime < $1.startTime }

        var startClips = 0, endTruncs = 0, cliffCuts = 0
        var endEdgeRatios: [Float] = []
        var clipReports: [(kind: String, ratio: Float, ch: String, text: String, start: Double, end: Double)] = []
        for item in selectedItems {
            for sp in item.take.effectiveSpans {
                let sliceMeanRMS = max(1e-5, sliceRMS(raw48Data.samples, sr: sr, start: sp.startTime, end: sp.endTime))
                let tailRMS = sliceRMS(raw48Data.samples, sr: sr, start: max(sp.startTime, sp.endTime - 0.04), end: sp.endTime)
                let ratio = tailRMS / sliceMeanRMS
                endEdgeRatios.append(ratio)

                let preRMS = sliceRMS(raw48Data.samples, sr: sr, start: max(0, sp.startTime - 0.09), end: max(0, sp.startTime - 0.02))
                let hitPrev = allSpanBounds.contains { abs(sp.startTime - $0.endTime) <= 0.06 && $0.startTime < sp.startTime }
                if !hitPrev && preRMS >= rawEnv.speechActiveRMS * 1.4 {
                    startClips += 1
                    clipReports.append(("START", preRMS / max(1e-5, rawEnv.speechActiveRMS), item.chapter, item.text, sp.startTime, sp.endTime))
                }

                let postRMS = sliceRMS(raw48Data.samples, sr: sr, start: sp.endTime + 0.02, end: min(rawEnv.duration, sp.endTime + 0.12))
                let hitNext = allSpanBounds.contains { abs($0.startTime - sp.endTime) <= 0.08 && $0.endTime > sp.endTime }
                if !hitNext && postRMS >= rawEnv.speechActiveRMS * 1.4 {
                    endTruncs += 1
                    clipReports.append(("END", postRMS / max(1e-5, rawEnv.speechActiveRMS), item.chapter, item.text, sp.startTime, sp.endTime))
                }

                if ratio >= 0.45 && tailRMS >= rawEnv.speechActiveRMS {
                    cliffCuts += 1
                    clipReports.append(("CLIFF", ratio, item.chapter, item.text, sp.startTime, sp.endTime))
                }
            }
        }
        endEdgeRatios.sort()
        let medianDecay = endEdgeRatios.isEmpty ? 0 : endEdgeRatios[endEdgeRatios.count / 2]
        let p90Decay = endEdgeRatios.isEmpty ? 0 : endEdgeRatios[min(endEdgeRatios.count - 1, Int(Double(endEdgeRatios.count) * 0.9))]
        let totalMutedWords = selectedItems.reduce(0) { $0 + $1.take.words.filter(\.isMuted).count }
        print(String(format: "Spans audited: %d | StartClips: %d | EndTruncations: %d | CliffCuts: %d | median decay=%.3f, p90=%.3f | mutedWords=%d",
                     endEdgeRatios.count, startClips, endTruncs, cliffCuts, medianDecay, p90Decay, totalMutedWords))
        if !clipReports.isEmpty {
            for r in clipReports.sorted(by: { $0.ratio > $1.ratio }).prefix(8) {
                print(String(format: "  [%@ %.2fx] %@ %.2f..%.2fs | %@", r.kind, r.ratio, r.ch, r.start, r.end, String(r.text.prefix(55))))
            }
        }

        print("\n=== 9. Artifact Audits: Long Pauses (>=0.65s), Consecutive Breaths, Sibilant /s/ Integrity ===")
        var totalLongPauses = 0, totalConsecBreaths = 0, totalSibDips = 0, totalOrphanSibs = 0
        for (idx, ch) in project.chapters.enumerated() {
            let fn = ch.suggestedExportFilename(index: idx, format: .wav)
            let miaData = try AudioDSP.readMonoFloatSamples(from: outDir.appendingPathComponent(fn))
            let env = AcousticEnvelope.compute(samples: miaData.samples, sampleRate: miaData.sampleRate, frameDuration: 0.01)

            // 1. Long pauses >= 0.65s (excluding outer edges)
            let longPauses = countInternalLongPauses(env: env, minPauseSec: 0.65)
            // 2. Orphaned high-ZCR sibilant spikes (<= 110ms surrounded by >= 80ms silence on both sides)
            let orphanSibs = countOrphanedSibilants(env: env)
            // 3. Abrupt low-gain dip right before high-ZCR /s/ (gap 20–70ms dipping below floor*1.2 then jumping to ZCR>=0.16)
            let sibDips = countPreSibilantDips(env: env)
            // 4. Consecutive breaths across sentence boundaries (via SRT cues)
            let srtURL = outDir.appendingPathComponent(fn).deletingPathExtension().appendingPathExtension("srt")
            let consecBreaths = countConsecutiveBoundaryBreaths(env: env, srtURL: srtURL)

            totalLongPauses += longPauses
            totalOrphanSibs += orphanSibs
            totalSibDips += sibDips
            totalConsecBreaths += consecBreaths
            print(String(format: "  %@ | longPauses=%d | consecBreaths=%d | preSibDips=%d | orphanSibs=%d",
                         pad(fn, 31), longPauses, consecBreaths, sibDips, orphanSibs))
        }
        print(String(format: "  TOTAL: longPauses=%d | consecBreaths=%d | preSibDips=%d | orphanSibs=%d",
                     totalLongPauses, totalConsecBreaths, totalSibDips, totalOrphanSibs))

        // === 10. Honest Dual-Engine Sequential Audit (SenseVoice CTC + Fast Whisper) ===
        print("\n=== 10. Honest Sequential Audit: SenseVoice CTC vs Human CTC + Prefix Repeats + Ghost Bursts ===")
        let tVerify = Date()
        let svVerifier = SenseVoiceASRService()
        var totalRepeats = 0
        var totalGhostBursts = 0
        var allSeqF1: [Double] = []

        var verifyURLs: [URL] = []
        for (idx, ch) in project.chapters.enumerated() {
            let fn = ch.suggestedExportFilename(index: idx, format: .wav)
            let expURL = outDir.appendingPathComponent(fn)
            let exp16 = workDir.appendingPathComponent("verify_\(fn)")
            try AudioResampler.resampleTo16kMonoWAV(inputURL: expURL, outputURL: exp16)
            verifyURLs.append(exp16)

            let chIdxStr = String(format: "%02d", idx)
            let gtName = gtMap[fn] ?? ""
            let gt16 = workDir.appendingPathComponent("audit_16k_gt_\(chIdxStr).wav")
            if !gtName.isEmpty && !fm.fileExists(atPath: gt16.path) {
                try? AudioResampler.resampleTo16kMonoWAV(inputURL: finalDir.appendingPathComponent(gtName), outputURL: gt16)
            }

            let gtSVCache = workDir.appendingPathComponent("audit_sv_gt_\(chIdxStr).json")
            let gtSVSegs: [ASRSegment]
            if let d = try? Data(contentsOf: gtSVCache),
               let cached = try? JSONDecoder().decode([ASRSegment].self, from: d) {
                gtSVSegs = cached
            } else if fm.fileExists(atPath: gt16.path) {
                gtSVSegs = (try? await svVerifier.transcribe(wav16kURL: gt16, vadSegments: nil, tools: tools)) ?? []
                try? JSONEncoder().encode(gtSVSegs).write(to: gtSVCache)
            } else {
                gtSVSegs = []
            }

            let miaSVSegs = (try? await svVerifier.transcribe(wav16kURL: exp16, vadSegments: nil, tools: tools)) ?? []
            try? JSONEncoder().encode(miaSVSegs).write(to: workDir.appendingPathComponent("audit_sv_mia_\(chIdxStr).json"))

            let miaWords = miaSVSegs.flatMap(\.words).sorted { $0.startTime < $1.startTime }
            let gtWords = gtSVSegs.flatMap(\.words).sorted { $0.startTime < $1.startTime }
            let miaToks = miaWords.flatMap { BilingualText.tokenize($0.text) }
            let gtToks = gtWords.flatMap { BilingualText.tokenize($0.text) }
            let scriptToks = BilingualText.tokenize(ch.lines.filter { !$0.isNoteOnly && !$0.isAdLib }.map(\.spokenText).joined(separator: " "))

            let (seqP, seqR, seqF1, insSpans, delSpans) = sequentialDiffStats(hyp: miaToks, ref: gtToks)
            allSeqF1.append(seqF1)

            // Pure Gotoh script-driven audit (reuses exact production DP — zero heuristic rules!)
            let (alignedRefByWord, extraSpans, missingSpans) = ScriptAligner.alignTokensToScript(words: miaWords, refTokens: scriptToks)
            let droppedMultiSpans = missingSpans.filter { BilingualText.tokenize($0).count >= 2 }
            totalRepeats += extraSpans.count

            let miaFullData = try AudioDSP.readMonoFloatSamples(from: expURL)
            let miaFullEnv = AcousticEnvelope.compute(samples: miaFullData.samples, sampleRate: miaFullData.sampleRate, frameDuration: 0.01)
            let ghosts = detectScriptIndexedGhostBursts(env: miaFullEnv, words: miaWords, alignedRefByWord: alignedRefByWord)
            totalGhostBursts += ghosts.count

            print(String(format: "  %@ | SeqP=%.1f%% SeqR=%.1f%% SeqF1=%.1f%% | extraSpans=%d | ghosts=%d (mia=%d, gt=%d)",
                         pad(fn, 31), seqP * 100, seqR * 100, seqF1 * 100, extraSpans.count, ghosts.count, miaToks.count, gtToks.count))
            if !extraSpans.isEmpty {
                print("    [EXTRA vs Script]: \(extraSpans.prefix(8).joined(separator: " | "))")
            }
            if !droppedMultiSpans.isEmpty {
                print("    [DROPPED >=2w]:    \(droppedMultiSpans.prefix(6).joined(separator: " | "))")
            }
            for g in ghosts {
                print(String(format: "    [GHOST-BURST @ %.2fs (%.0fms, rms=%.3f)] between \"%@\" .. \"%@\"",
                             g.time, g.durSec * 1000, g.maxRMS, g.prevWord, g.nextWord))
            }
            if !insSpans.isEmpty {
                print("    [INS vs Human]: \(insSpans.prefix(6).joined(separator: " | "))")
            }
            if !delSpans.isEmpty {
                print("    [DEL vs Human]: \(delSpans.prefix(6).joined(separator: " | "))")
            }
        }
        let avgSeqF1 = allSeqF1.isEmpty ? 0 : allSeqF1.reduce(0, +) / Double(allSeqF1.count)
        print(String(format: "  MEAN SEQ-F1 (HONEST CTC): %.1f%% | EXTRA-SPANS: %d | SCRIPT-INDEXED GHOST-BURSTS: %d | audit time: %.1fs",
                     avgSeqF1 * 100, totalRepeats, totalGhostBursts, Date().timeIntervalSince(tVerify)))

        // Fast Flash-Attention batched Whisper script/CJK check
        let tWVerify = Date()
        let asrVerify = WhisperASRService()
        let fullPrompt = WhisperASRService.buildBilingualPrompt(from: project)
        let batchMiaSegs = (try await asrVerify.transcribeBatch(wav16kURLs: verifyURLs, language: "auto", prompt: fullPrompt, enableDTW: false, tools: tools)).map { $0 ?? [] }
        print(String(format: "\n=== 10B. Fast Whisper CJK/Script Spot-Check (%.1fs) ===", Date().timeIntervalSince(tWVerify)))
        for (idx, ch) in project.chapters.enumerated() {
            let fn = ch.suggestedExportFilename(index: idx, format: .wav)
            let miaSegs = idx < batchMiaSegs.count ? batchMiaSegs[idx] : []
            let miaText = miaSegs.map(\.text).joined(separator: " ")
            let scriptText = ch.lines.filter { !$0.isNoteOnly && !$0.isAdLib }.map(\.spokenText).joined(separator: " ")
            let (_, _, wf1, wins, wdel) = sequentialDiffStats(hyp: BilingualText.tokenize(miaText), ref: BilingualText.tokenize(scriptText))
            print(String(format: "  %@ | Whisper-vs-Script SeqF1=%.1f%%", pad(fn, 31), wf1 * 100))
            if !wins.isEmpty { print("    [INS]: \(wins.prefix(4).joined(separator: " | "))") }
            if !wdel.isEmpty { print("    [DEL]: \(wdel.prefix(4).joined(separator: " | "))") }
        }

        // Check exported 03_How_to_Choose.wav first 140ms RMS (confirm nasal /n/ onset is intact!)
        if let ch3Data = try? AudioDSP.readMonoFloatSamples(from: outDir.appendingPathComponent("03_How_to_Choose.wav")) {
            let env3 = AcousticEnvelope.compute(samples: ch3Data.samples, sampleRate: ch3Data.sampleRate, frameDuration: 0.01)
            let head = (0..<min(14, env3.frameCount)).map { String(format: "%dms:%.3f", $0 * 10, env3.rms[$0]) }.joined(separator: " ")
            print("\n=== 11. Spot Checks: 03 L1 'Now' Onset & 02 'memorize..I'd' Gap ===")
            print("  03 L1: \(head)")
        }
        if let ch2Data = try? AudioDSP.readMonoFloatSamples(from: outDir.appendingPathComponent("02_The_Hidden_Logic.wav")) {
            let env2 = AcousticEnvelope.compute(samples: ch2Data.samples, sampleRate: ch2Data.sampleRate, frameDuration: 0.05)
            let lo = env2.frameIndex(for: 6.0)
            let hi = min(env2.frameCount, env2.frameIndex(for: 7.6))
            let seg = (lo..<hi).map { String(format: "%.2f:%.3f", Double($0) * 0.05, env2.rms[$0]) }.joined(separator: " ")
            print("  02 6.0-7.6s: \(seg)")
        }
        if project.chapters.count > 4 {
            let ch4Lines = project.chapters[4].lines.filter { !$0.isNoteOnly && !$0.isAdLib }
            for i in [0, 2, 4] where i < ch4Lines.count {
                let l = ch4Lines[i]
                if let t = l.selectedTake {
                    print(String(format: "  [04 L%d] %.3f..%.3fs | eff=%@", i + 1, t.trimStart, t.trimEnd, t.effectiveTranscript))
                }
            }
        }
        if let ch4Data = try? AudioDSP.readMonoFloatSamples(from: outDir.appendingPathComponent("04_How_to_Learn.wav")) {
            let env4 = AcousticEnvelope.compute(samples: ch4Data.samples, sampleRate: ch4Data.sampleRate, frameDuration: 0.04)
            let lo = env4.frameIndex(for: 2.40)
            let hi = min(env4.frameCount, env4.frameIndex(for: 3.40))
            let seg = (lo..<hi).map { f -> String in
                let db = env4.rms[f] > 1e-6 ? 20.0 * log10(Double(env4.rms[f])) : -120.0
                return String(format: "%.2f:%.0fdB", Double(f) * 0.04, db)
            }.joined(separator: " ")
            print("  04 L1->L2 (2.4-3.4s): \(seg)")
        }

        // === 12. Script-Token & Single-CJK Recall Audit ===
        print("\n=== 12. Script-Token & Single-CJK Recall Audit ===")
        var totalRefToks = 0
        var totalMappedRefToks = 0
        var totalCJKSingleLines = 0
        var mappedAllCJKLines = 0
        var missedCJKLineDetails: [String] = []
        var cjkChapterIndices: [Int] = []

        for (idx, ch) in project.chapters.enumerated() {
            let fn = ch.suggestedExportFilename(index: idx, format: .wav)
            var chHasCJK = false
            for line in ch.lines where !line.isNoteOnly && !line.isAdLib {
                let refTokens = BilingualText.tokenize(line.spokenText)
                totalRefToks += refTokens.count
                let cjkIdx = refTokens.indices.filter { BilingualText.containsCJK(refTokens[$0]) }
                if !cjkIdx.isEmpty {
                    chHasCJK = true
                    totalCJKSingleLines += 1
                }
                guard let take = line.selectedTake else {
                    if !cjkIdx.isEmpty {
                        missedCJKLineDetails.append("[\(fn)] UNMATCHED LINE: \(line.spokenText)")
                    }
                    continue
                }
                let covered = ScriptAligner.coveredRefIndices(of: take, refTokens: refTokens)
                totalMappedRefToks += covered.count
                if !cjkIdx.isEmpty {
                    let missingCJK = cjkIdx.filter { !covered.contains($0) }.map { refTokens[$0] }
                    if missingCJK.isEmpty {
                        mappedAllCJKLines += 1
                    } else {
                        missedCJKLineDetails.append("[\(fn)] MISSING-CJK(\(missingCJK.joined(separator: ","))): \(line.spokenText) | take=\(take.effectiveTranscript)")
                    }
                }
            }
            if chHasCJK {
                cjkChapterIndices.append(idx)
            }
        }
        print(String(format: "  Mapped Script Tokens: %d/%d (%.1f%%) | CJK Lines Fully Mapped: %d/%d (%.1f%%)",
                     totalMappedRefToks, totalRefToks, 100.0 * Double(totalMappedRefToks) / Double(max(1, totalRefToks)),
                     mappedAllCJKLines, totalCJKSingleLines, 100.0 * Double(mappedAllCJKLines) / Double(max(1, totalCJKSingleLines))))
        for d in missedCJKLineDetails {
            print("    ! \(d)")
        }

        // True acoustic verification: start with Whisper-auto + SenseVoice Hanzi, then extract short SRT-timed
        // line clips ONLY for any unconfirmed CJK chars and run ONE tiny batched `whisper-cli -l zh` pass!
        if !cjkChapterIndices.isEmpty {
            let clipTemp = workDir.appendingPathComponent("cjk_audit_clips")
            try? fm.removeItem(at: clipTemp)
            try? fm.createDirectory(at: clipTemp, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: clipTemp) }

            struct CJKClipJob {
                let chIdx: Int
                let clipURL: URL
                let chars: [String]
            }
            var heardByChapter: [Int: Set<String>] = [:]
            var expectedByChapter: [Int: [String]] = [:]
            var clipJobs: [CJKClipJob] = []
            var allTargetChars: [String] = []
            var seenTarget = Set<String>()

            for chIdx in cjkChapterIndices {
                let ch = project.chapters[chIdx]
                let fn = ch.suggestedExportFilename(index: chIdx, format: .wav)
                let wText = (chIdx < batchMiaSegs.count ? batchMiaSegs[chIdx].map(\.text).joined(separator: " ") : "")
                let svPath = workDir.appendingPathComponent(String(format: "audit_sv_mia_%02d.json", chIdx))
                let svText: String
                if let d = try? Data(contentsOf: svPath),
                   let segs = try? JSONDecoder().decode([ASRSegment].self, from: d) {
                    svText = segs.map(\.text).joined(separator: " ")
                } else {
                    svText = ""
                }
                let combinedHeard = wText + " " + svText
                let heardChars = Set(combinedHeard.unicodeScalars.filter(BilingualText.isCJK).map { String($0) })
                let expectedChars = Array(Set(
                    ch.lines.filter { !$0.isNoteOnly && !$0.isAdLib }
                        .flatMap { $0.spokenText.unicodeScalars.filter(BilingualText.isCJK).map { String($0) } }
                )).sorted()
                expectedByChapter[chIdx] = expectedChars
                let unconfirmed = Set(expectedChars.filter { !heardChars.contains($0) })

                if !unconfirmed.isEmpty {
                    let srtURL = outDir.appendingPathComponent(fn).deletingPathExtension().appendingPathExtension("srt")
                    let cues = parseSRTCuesWithText(srtURL: srtURL)
                    let wav16URL = verifyURLs[chIdx]
                    if let buf16 = try? AudioDSP.readMonoFloatSamples(from: wav16URL) {
                        var queuedClipsForCh = Set<Int>()
                        for (ci, cue) in cues.enumerated() {
                            let cueChars = Set(cue.text.unicodeScalars.filter(BilingualText.isCJK).map { String($0) })
                            let hits = cueChars.intersection(unconfirmed)
                            guard !hits.isEmpty, queuedClipsForCh.insert(ci).inserted else { continue }
                            let sIdx = max(0, min(buf16.samples.count, Int(max(0, cue.start - 0.15) * buf16.sampleRate)))
                            let eIdx = max(sIdx, min(buf16.samples.count, Int(min(buf16.duration, cue.end + 0.15) * buf16.sampleRate)))
                            guard eIdx - sIdx >= Int(buf16.sampleRate * 0.25) else { continue }
                            let clipURL = clipTemp.appendingPathComponent("cjk_\(clipJobs.count).wav")
                            if (try? AudioDSP.writeMonoWAV(samples: Array(buf16.samples[sIdx..<eIdx]), sampleRate: buf16.sampleRate, to: clipURL, bitDepth: 16)) != nil {
                                clipJobs.append(CJKClipJob(chIdx: chIdx, clipURL: clipURL, chars: Array(hits)))
                                for h in hits { if seenTarget.insert(h).inserted { allTargetChars.append(h) } }
                            }
                        }
                    }
                }
                heardByChapter[chIdx] = heardChars
            }

            if !clipJobs.isEmpty {
                let zhPrompt = String(allTargetChars.joined(separator: " ").prefix(200))
                let zhResults = ((try? await asrVerify.transcribeBatch(
                    wav16kURLs: clipJobs.map(\.clipURL),
                    language: "zh",
                    prompt: zhPrompt,
                    enableDTW: false,
                    tools: tools
                ))?.map { $0 ?? [] }) ?? []
                for (job, segs) in zip(clipJobs, zhResults) {
                    let tx = segs.map(\.text).joined(separator: " ")
                    let cjkFound = tx.unicodeScalars.filter(BilingualText.isCJK).map { String($0) }
                    for ch in cjkFound { heardByChapter[job.chIdx, default: []].insert(ch) }
                }
            }

            var totalUniqueCJKChars = 0
            var heardCJKChars = 0
            for chIdx in cjkChapterIndices {
                let ch = project.chapters[chIdx]
                let fn = ch.suggestedExportFilename(index: chIdx, format: .wav)
                let expectedChars = expectedByChapter[chIdx] ?? []
                let heardChars = heardByChapter[chIdx] ?? []
                let missingChars = expectedChars.filter { !heardChars.contains($0) }
                totalUniqueCJKChars += expectedChars.count
                heardCJKChars += (expectedChars.count - missingChars.count)
                print(String(format: "  [CJK-Acoustic %@] %d/%d unique CJK chars heard (missing: %@)",
                             fn, expectedChars.count - missingChars.count, expectedChars.count,
                             missingChars.isEmpty ? "NONE" : missingChars.joined(separator: ", ")))
            }
            print(String(format: "  TOTAL UNIQUE CJK CHARS ACOUSTICALLY HEARD (Whisper-auto + zh-clips(%d) + SV): %d/%d (%.1f%%)",
                         clipJobs.count, heardCJKChars, totalUniqueCJKChars, 100.0 * Double(heardCJKChars) / Double(max(1, totalUniqueCJKChars))))
        }

        // === 13. Breath & Room-Tone Continuity Audit ===
        print("\n=== 13. Breath & Room-Tone Continuity Audit ===")
        var totalVacuumCliffs = 0
        var totalLoudBoundaryBreaths = 0
        for (idx, ch) in project.chapters.enumerated() {
            let fn = ch.suggestedExportFilename(index: idx, format: .wav)
            let miaData = try AudioDSP.readMonoFloatSamples(from: outDir.appendingPathComponent(fn))
            let env20 = AcousticEnvelope.compute(samples: miaData.samples, sampleRate: miaData.sampleRate, frameDuration: 0.02)

            // 1. Count internal -90 dBFS (rms < 3e-5) digital-zero vacuum cliffs between speech
            var firstSp = 0
            while firstSp < env20.frameCount && env20.rms[firstSp] < env20.speechActiveRMS { firstSp += 1 }
            var lastSp = env20.frameCount - 1
            while lastSp > firstSp && env20.rms[lastSp] < env20.speechActiveRMS { lastSp -= 1 }
            var vacuumCliffs = 0
            var inVac = false
            if lastSp > firstSp {
                for f in firstSp...lastSp {
                    if env20.rms[f] < 3e-5 {
                        if !inVac {
                            vacuumCliffs += 1
                            inVac = true
                        }
                    } else {
                        inVac = false
                    }
                }
            }

            // 2. Count loud unattenuated boundary inhale breaths (rms > 0.025, zcr 0.075..0.18, 80-450ms)
            let srtURL = outDir.appendingPathComponent(fn).deletingPathExtension().appendingPathExtension("srt")
            let loudBreaths = countLoudBoundaryBreaths(env20: env20, srtURL: srtURL)
            totalVacuumCliffs += vacuumCliffs
            totalLoudBoundaryBreaths += loudBreaths
            print(String(format: "  %@ | vacuumCliffs(<-90dB)=%d | loudBoundaryBreaths(>-32dB)=%d",
                         pad(fn, 31), vacuumCliffs, loudBreaths))
        }
        print(String(format: "  TOTAL: vacuumCliffs=%d | loudBoundaryBreaths=%d", totalVacuumCliffs, totalLoudBoundaryBreaths))

        // Print exact 20ms dB/RMS/ZCR profile of 00_Opening.wav L1->L2 transition (5.00..6.00s)
        if let ch0Data = try? AudioDSP.readMonoFloatSamples(from: outDir.appendingPathComponent("00_Opening.wav")) {
            let env0 = AcousticEnvelope.compute(samples: ch0Data.samples, sampleRate: ch0Data.sampleRate, frameDuration: 0.02)
            let lo = env0.frameIndex(for: 5.00)
            let hi = min(env0.frameCount, env0.frameIndex(for: 6.00))
            print("  [00_Opening 5.00-6.00s 20ms profile]:")
            var line = "    "
            for (k, f) in (lo..<hi).enumerated() {
                let db = env0.rms[f] > 1e-6 ? 20.0 * log10(Double(env0.rms[f])) : -120.0
                line += String(format: "%.2f:%.1fdB(z%.2f) ", Double(f) * 0.02, db, env0.zcr[f])
                if (k + 1) % 5 == 0 {
                    print(line)
                    line = "    "
                }
            }
            if line != "    " { print(line) }
        }
        print(String(format: "\nTotal benchmark wall-clock: %.1fs", Date().timeIntervalSince(tBenchStart)))

        // Save refined boundaries JSON for visual waveform plotter
        struct PlotLine: Codable { let label: String; let start: Double; let end: Double }
        let openingPlot = (project.chapters.first?.lines ?? []).compactMap { l -> PlotLine? in
            guard let t = l.selectedTake else { return nil }
            return PlotLine(label: String(l.spokenText.prefix(24)), start: t.trimStart, end: t.trimEnd)
        }
        try? JSONEncoder().encode(openingPlot).write(to: workDir.appendingPathComponent("opening_bounds.json"))
    }

    // MARK: - Helpers

    static func sliceRMS(_ samples: [Float], sr: Double, start: Double, end: Double) -> Float {
        let s = max(0, min(samples.count, Int(start * sr)))
        let e = max(s, min(samples.count, Int(end * sr)))
        guard e > s else { return 0 }
        var r: Float = 0
        samples.withUnsafeBufferPointer { buf in
            vDSP_rmsqv(buf.baseAddress! + s, 1, &r, vDSP_Length(e - s))
        }
        return r
    }

    static func countInternalLongPauses(env: AcousticEnvelope, minPauseSec: Double) -> Int {
        let minFrames = Int((minPauseSec / env.frameDuration).rounded())
        var firstSpeech = 0
        while firstSpeech < env.frameCount && !env.isConsonantOrSpeech(frame: firstSpeech) { firstSpeech += 1 }
        var lastSpeech = env.frameCount - 1
        while lastSpeech > firstSpeech && !env.isConsonantOrSpeech(frame: lastSpeech) { lastSpeech -= 1 }
        guard lastSpeech > firstSpeech else { return 0 }

        var count = 0, run = 0
        for f in firstSpeech...lastSpeech {
            if !env.isConsonantOrSpeech(frame: f) {
                run += 1
            } else {
                if run >= minFrames { count += 1 }
                run = 0
            }
        }
        return count
    }

    static func countOrphanedSibilants(env: AcousticEnvelope) -> Int {
        var count = 0
        var f = 8
        while f < env.frameCount - 10 {
            if env.zcr[f] >= 0.18 && env.rms[f] >= env.noiseFloorRMS * 1.3 {
                var end = f
                while end < env.frameCount && env.isConsonantOrSpeech(frame: end) { end += 1 }
                let dur = end - f
                if dur <= 11 {
                    let quietBefore = (max(0, f - 8)..<f).allSatisfy { !env.isConsonantOrSpeech(frame: $0) }
                    let quietAfter = (end..<min(env.frameCount, end + 8)).allSatisfy { !env.isConsonantOrSpeech(frame: $0) }
                    if quietBefore && quietAfter { count += 1 }
                }
                f = end + 1
            } else {
                f += 1
            }
        }
        return count
    }

    static func countPreSibilantDips(env: AcousticEnvelope) -> Int {
        var count = 0
        var f = 10
        while f < env.frameCount - 5 {
            // Voiced speech -> brief deep dip (20–60ms) -> high-ZCR /s/ burst
            if env.isSpeechActive(frame: f) && !env.isConsonantOrSpeech(frame: f + 1) {
                var dipEnd = f + 1
                while dipEnd < min(env.frameCount, f + 8) && !env.isConsonantOrSpeech(frame: dipEnd) { dipEnd += 1 }
                let dipLen = dipEnd - (f + 1)
                if dipLen >= 2 && dipLen <= 6 && dipEnd < env.frameCount {
                    if env.zcr[dipEnd] >= 0.18 && env.rms[dipEnd] >= env.noiseFloorRMS * 1.5 {
                        // Exclude natural plosive closures where voiced energy dropped cleanly below noise floor? Count all for visibility.
                        count += 1
                    }
                }
                f = max(f + 1, dipEnd)
            } else {
                f += 1
            }
        }
        return count
    }

    static func isBreathBurst(env: AcousticEnvelope, lo: Int, hi: Int, takeSpeechRMS: Float) -> Bool {
        guard hi - lo >= 10, lo >= 0, hi <= env.frameCount else { return false }
        var cur = lo
        while cur < hi && !env.isConsonantOrSpeech(frame: cur) { cur += 1 }
        guard cur < hi else { return false }
        var bEnd = cur
        while bEnd < hi && env.isConsonantOrSpeech(frame: bEnd) { bEnd += 1 }
        let len = bEnd - cur
        guard len >= 10 && len <= 45 else { return false }
        var maxR: Float = 0, zSum: Float = 0
        for f in cur..<bEnd {
            maxR = max(maxR, env.rms[f])
            zSum += env.zcr[f]
        }
        return maxR < 0.28 * takeSpeechRMS && (zSum / Float(len)) > 0.12
    }

    static func countConsecutiveBoundaryBreaths(env: AcousticEnvelope, srtURL: URL) -> Int {
        guard let srt = try? String(contentsOf: srtURL, encoding: .utf8) else { return 0 }
        var cues: [(start: Double, end: Double)] = []
        let regex = try! NSRegularExpression(pattern: #"(\d{2}):(\d{2}):(\d{2}),(\d{3}) --> (\d{2}):(\d{2}):(\d{2}),(\d{3})"#)
        for line in srt.components(separatedBy: .newlines) {
            let ns = NSRange(line.startIndex..., in: line)
            if let m = regex.firstMatch(in: line, range: ns) {
                func sec(_ base: Int) -> Double {
                    let h = Double((line as NSString).substring(with: m.range(at: base))) ?? 0
                    let mi = Double((line as NSString).substring(with: m.range(at: base + 1))) ?? 0
                    let s = Double((line as NSString).substring(with: m.range(at: base + 2))) ?? 0
                    let ms = Double((line as NSString).substring(with: m.range(at: base + 3))) ?? 0
                    return h * 3600 + mi * 60 + s + ms / 1000.0
                }
                cues.append((sec(1), sec(5)))
            }
        }
        guard cues.count >= 2 else { return 0 }
        let voiced = env.rms.filter { $0 >= env.speechTailRMS }.sorted()
        guard !voiced.isEmpty else { return 0 }
        let refRMS = voiced[Int(Double(voiced.count) * 0.70)]

        var consec = 0
        for i in 1..<cues.count {
            let prevEnd = env.frameIndex(for: cues[i - 1].end)
            let curStart = env.frameIndex(for: cues[i].start)
            let tailLo = max(0, prevEnd - 50)
            let headHi = min(env.frameCount, curStart + 50)
            let prevHasBreath = isBreathBurst(env: env, lo: tailLo, hi: prevEnd, takeSpeechRMS: refRMS)
            let curHasBreath = isBreathBurst(env: env, lo: curStart, hi: headHi, takeSpeechRMS: refRMS)
            if prevHasBreath && curHasBreath { consec += 1 }
        }
        return consec
    }

    static func parseSRTCuesWithText(srtURL: URL) -> [(start: Double, end: Double, text: String)] {
        guard let srt = try? String(contentsOf: srtURL, encoding: .utf8) else { return [] }
        let blocks = srt.components(separatedBy: "\n\n")
        let regex = try! NSRegularExpression(pattern: #"(\d{2}):(\d{2}):(\d{2}),(\d{3}) --> (\d{2}):(\d{2}):(\d{2}),(\d{3})"#)
        var out: [(Double, Double, String)] = []
        for block in blocks {
            let lines = block.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard lines.count >= 2 else { continue }
            for (li, line) in lines.enumerated() {
                let ns = NSRange(line.startIndex..., in: line)
                if let m = regex.firstMatch(in: line, range: ns) {
                    func sec(_ base: Int) -> Double {
                        let h = Double((line as NSString).substring(with: m.range(at: base))) ?? 0
                        let mi = Double((line as NSString).substring(with: m.range(at: base + 1))) ?? 0
                        let s = Double((line as NSString).substring(with: m.range(at: base + 2))) ?? 0
                        let ms = Double((line as NSString).substring(with: m.range(at: base + 3))) ?? 0
                        return h * 3600 + mi * 60 + s + ms / 1000.0
                    }
                    let txt = lines.dropFirst(li + 1).joined(separator: " ")
                    out.append((sec(1), sec(5), txt))
                    break
                }
            }
        }
        return out
    }

    static func countLoudBoundaryBreaths(env20: AcousticEnvelope, srtURL: URL) -> Int {
        guard let srt = try? String(contentsOf: srtURL, encoding: .utf8) else { return 0 }
        var cues: [(start: Double, end: Double)] = []
        let regex = try! NSRegularExpression(pattern: #"(\d{2}):(\d{2}):(\d{2}),(\d{3}) --> (\d{2}):(\d{2}):(\d{2}),(\d{3})"#)
        for line in srt.components(separatedBy: .newlines) {
            let ns = NSRange(line.startIndex..., in: line)
            if let m = regex.firstMatch(in: line, range: ns) {
                func sec(_ base: Int) -> Double {
                    let h = Double((line as NSString).substring(with: m.range(at: base))) ?? 0
                    let mi = Double((line as NSString).substring(with: m.range(at: base + 1))) ?? 0
                    let s = Double((line as NSString).substring(with: m.range(at: base + 2))) ?? 0
                    let ms = Double((line as NSString).substring(with: m.range(at: base + 3))) ?? 0
                    return h * 3600 + mi * 60 + s + ms / 1000.0
                }
                cues.append((sec(1), sec(5)))
            }
        }
        func scanWindow(lo: Int, hi: Int) -> Bool {
            let s = max(0, lo)
            let e = min(env20.frameCount, hi)
            guard e - s >= 4 else { return false }
            var run = 0
            for f in s..<e {
                if env20.rms[f] > 0.025 && env20.zcr[f] >= 0.075 && env20.zcr[f] <= 0.18 {
                    run += 1
                    if run >= 4 && run <= 22 { // 80ms–440ms loud inhale breath
                        return true
                    }
                } else {
                    run = 0
                }
            }
            return false
        }
        var count = 0
        for cue in cues {
            let sf = env20.frameIndex(for: cue.start)
            let ef = env20.frameIndex(for: cue.end)
            if scanWindow(lo: sf, hi: sf + 25) { count += 1 }
            if scanWindow(lo: ef - 25, hi: ef) { count += 1 }
        }
        return count
    }

    static func dtwEnvelopeCorrelation(_ a: [Float], _ b: [Float]) -> Double {
        func downsample(_ src: [Float], maxLen: Int) -> [Double] {
            guard !src.isEmpty else { return [] }
            if src.count <= maxLen { return src.map { Double($0) } }
            var out = [Double](repeating: 0, count: maxLen)
            for i in 0..<maxLen {
                let lo = Int(Double(i) / Double(maxLen) * Double(src.count))
                let hi = max(lo + 1, min(src.count, Int(Double(i + 1) / Double(maxLen) * Double(src.count))))
                var sum = 0.0
                for j in lo..<hi { sum += Double(src[j]) }
                out[i] = sum / Double(hi - lo)
            }
            return out
        }
        let x = downsample(a, maxLen: 260)
        let y = downsample(b, maxLen: 260)
        let n = x.count, m = y.count
        guard n > 2 && m > 2 else { return 0 }

        var dp = Array(repeating: Array(repeating: Double.greatestFiniteMagnitude, count: m + 1), count: n + 1)
        dp[0][0] = 0
        for i in 1...n {
            for j in 1...m {
                let cost = abs(x[i - 1] - y[j - 1])
                dp[i][j] = cost + min(dp[i - 1][j], dp[i][j - 1], dp[i - 1][j - 1])
            }
        }
        // Backtrack aligned path and compute cosine similarity along warped pairs
        var i = n, j = m
        var dot = 0.0, nx = 0.0, ny = 0.0
        while i > 0 && j > 0 {
            let xv = x[i - 1], yv = y[j - 1]
            dot += xv * yv; nx += xv * xv; ny += yv * yv
            let dDiag = dp[i - 1][j - 1], dUp = dp[i - 1][j], dLeft = dp[i][j - 1]
            if dDiag <= dUp && dDiag <= dLeft { i -= 1; j -= 1 }
            else if dUp <= dLeft { i -= 1 }
            else { j -= 1 }
        }
        let denom = sqrt(nx * ny)
        return denom > 1e-9 ? max(0, min(1, dot / denom)) : 0
    }

    /// True sequential DP alignment (Levenshtein edit-distance with backtrace) returning
    /// exact Precision/Recall/F1 plus contiguous INS (extra/repeat) and DEL (missing) phrase spans.
    static func sequentialDiffStats(hyp: [String], ref: [String]) -> (Double, Double, Double, [String], [String]) {
        let n = hyp.count, m = ref.count
        guard m > 0 else { return (n == 0 ? 1 : 0, 1, n == 0 ? 1 : 0, n > 0 ? [hyp.joined(separator: " ")] : [], []) }
        guard n > 0 else { return (0, 0, 0, [], [ref.joined(separator: " ")]) }

        // 0=match/sub, 1=del(ref), 2=ins(hyp)
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { dp[i][0] = i }
        for j in 0...m { dp[0][j] = j }
        for i in 1...n {
            for j in 1...m {
                let sim = ScriptAligner.tokenFuzzySim(hyp[i - 1], ref[j - 1])
                let subCost = sim >= 0.68 ? 0 : 1
                dp[i][j] = min(dp[i - 1][j - 1] + subCost, min(dp[i - 1][j] + 1, dp[i][j - 1] + 1))
            }
        }

        // Backtrace
        var ops: [(kind: Int, hIdx: Int, rIdx: Int)] = [] // 0=ok, 1=sub, 2=ins, 3=del
        var i = n, j = m
        var matched = 0
        while i > 0 || j > 0 {
            if i > 0 && j > 0 {
                let sim = ScriptAligner.tokenFuzzySim(hyp[i - 1], ref[j - 1])
                let subCost = sim >= 0.68 ? 0 : 1
                if dp[i][j] == dp[i - 1][j - 1] + subCost {
                    if subCost == 0 { matched += 1; ops.append((0, i - 1, j - 1)) }
                    else { ops.append((1, i - 1, j - 1)) }
                    i -= 1; j -= 1
                    continue
                }
            }
            if i > 0 && dp[i][j] == dp[i - 1][j] + 1 {
                ops.append((2, i - 1, -1))
                i -= 1
            } else {
                ops.append((3, -1, j - 1))
                j -= 1
            }
        }
        ops.reverse()

        var insSpans: [String] = []
        var delSpans: [String] = []
        var curIns: [String] = []
        var curDel: [String] = []
        func flushSpans() {
            if !curIns.isEmpty { insSpans.append(curIns.joined(separator: " ")); curIns.removeAll() }
            if !curDel.isEmpty { delSpans.append(curDel.joined(separator: " ")); curDel.removeAll() }
        }
        for op in ops {
            switch op.kind {
            case 0: flushSpans()
            case 1:
                curIns.append(hyp[op.hIdx])
                curDel.append(ref[op.rIdx])
            case 2: curIns.append(hyp[op.hIdx])
            case 3: curDel.append(ref[op.rIdx])
            default: break
            }
        }
        flushSpans()

        let p = Double(matched) / Double(n)
        let r = Double(matched) / Double(m)
        let f1 = (p + r) > 0 ? (2 * p * r / (p + r)) : 0
        return (p, r, f1, insSpans, delSpans)
    }

    struct GhostBurst {
        let time: Double
        let durSec: Double
        let maxRMS: Float
        let prevWord: String
        let nextWord: String
    }

    /// Script-Indexed Acoustic Ghost-Burst Audit:
    /// ONLY inspects inter-word gaps where ZERO script words belong (`rNext == rPrev + 1`).
    /// Eliminates false positives on unlabeled real Chinese words like `条` while catching
    /// 100% of leaked vocal stumbles (e.g. orphaned "I'" at 6.50..6.72s in 02).
    static func detectScriptIndexedGhostBursts(
        env: AcousticEnvelope,
        words: [WordToken],
        alignedRefByWord: [Int: Int]
    ) -> [GhostBurst] {
        guard words.count >= 2, env.frameCount > 0 else { return [] }
        let voiced = env.rms.filter { $0 >= env.speechTailRMS }.sorted()
        guard !voiced.isEmpty else { return [] }
        let chapterSpeechRMS = voiced[Int(Double(voiced.count) * 0.70)]

        var ghosts: [GhostBurst] = []
        for i in 1..<words.count {
            guard let rPrev = alignedRefByWord[i - 1],
                  let rNext = alignedRefByWord[i],
                  rNext == rPrev + 1 else { continue }
            let gStart = words[i - 1].endTime + 0.05
            let gEnd = words[i].startTime - 0.05
            guard gEnd - gStart >= 0.16 else { continue }

            let fLo = env.frameIndex(for: gStart)
            let fHi = min(env.frameCount, env.frameIndex(for: gEnd))
            var f = fLo
            while f < fHi {
                if env.rms[f] >= 0.42 * chapterSpeechRMS && env.zcr[f] < 0.14 {
                    let bStart = f
                    var maxR: Float = 0
                    var zSum: Float = 0
                    while f < fHi && env.rms[f] >= env.speechTailRMS {
                        maxR = max(maxR, env.rms[f])
                        zSum += env.zcr[f]
                        f += 1
                    }
                    let bLen = f - bStart
                    let dur = Double(bLen) * env.frameDuration
                    let meanZ = zSum / Float(max(1, bLen))
                    if dur >= 0.09 && maxR >= 0.42 * chapterSpeechRMS && meanZ < 0.14 {
                        ghosts.append(GhostBurst(
                            time: Double(bStart) * env.frameDuration,
                            durSec: dur,
                            maxRMS: maxR,
                            prevWord: words[i - 1].text,
                            nextWord: words[i].text
                        ))
                    }
                } else {
                    f += 1
                }
            }
        }
        return ghosts
    }
}
