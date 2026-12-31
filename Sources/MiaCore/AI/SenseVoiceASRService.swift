import Foundation

public enum SenseVoiceASRError: LocalizedError {
    case toolsMissing
    case cancelled
    case processFailed(String)

    public var errorDescription: String? {
        switch self {
        case .toolsMissing: return "未找到本地 SenseVoice 模型或 sherpa-onnx 执行文件"
        case .cancelled: return "已取消 SenseVoice 识别"
        case .processFailed(let msg): return "SenseVoice 识别失败：\(msg)"
        }
    }
}

public struct SenseVoiceUtterance: Codable, Equatable, Sendable {
    public var filename: String
    public var lang: String
    public var event: String
    public var text: String
    public var tokens: [String]
    public var timestamps: [Double]

    public init(
        filename: String,
        lang: String = "",
        event: String = "",
        text: String,
        tokens: [String],
        timestamps: [Double]
    ) {
        self.filename = filename
        self.lang = lang
        self.event = event
        self.text = text
        self.tokens = tokens
        self.timestamps = timestamps
    }
}

/// Independent CTC-based bilingual ASR verifier (SenseVoiceSmall int8 via sherpa-onnx).
/// Runs ~50-60x faster than realtime on Apple Silicon CPU with monotonic 60ms CTC token timestamps,
/// serving as an independent acoustic cross-check against Whisper's autoregressive decoder.
public final class SenseVoiceASRService: @unchecked Sendable {
    private let lock = NSLock()
    private var activeProcesses: [Process] = []
    private var isCancelled = false

    public init() {}

    public func cancel() {
        let procs: [Process] = lock.withLock {
            isCancelled = true
            return activeProcesses
        }
        for proc in procs where proc.isRunning {
            proc.terminate()
        }
    }

    /// Transcribes a 16kHz mono WAV by packing consecutive Silero VAD segments into uniform
    /// ~20s compacted 16-bit PCM WAV chunks (eliminating variable-length padding waste and RAM spikes),
    /// decoding them in small equal-length batches with one model load (or one per batch without the worker),
    /// and remapping every returned token back onto the exact original recording timeline.
    public func transcribe(
        wav16kURL: URL,
        vadSegments: [SpeechSegment]? = nil,
        language: String = "auto",
        tools: BundledTools? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [ASRSegment] {
        guard let resolved = tools ?? BundledTools.locate(),
              let cliURL = resolved.sherpaOfflineURL,
              let modelURL = resolved.senseVoiceModelURL,
              let tokensURL = resolved.senseVoiceTokensURL,
              resolved.hasSenseVoice else {
            throw SenseVoiceASRError.toolsMissing
        }

        lock.withLock { isCancelled = false }

        let audio = try AudioDSP.readMonoFloatSamples(from: wav16kURL)
        guard !audio.samples.isEmpty else { return [] }
        let sr = audio.sampleRate
        let totalSamples = audio.samples.count

        // Build clean speech ranges <= 20s and pack them into uniform ~20s compacted chunks
        let rawSegments: [SpeechSegment]
        if let segs = vadSegments, !segs.isEmpty {
            rawSegments = Self.splitLongSpeechSegments(segs.sorted { $0.start < $1.start }, maxDuration: 20.0)
        } else {
            rawSegments = Self.chunkDuration(total: audio.duration, maxDuration: 20.0).map {
                SpeechSegment(start: $0.start, end: $0.end)
            }
        }
        guard !rawSegments.isEmpty else { return [] }

        let packedGroups = Self.packSegmentsIntoUniformChunks(rawSegments, targetChunkSec: 20.0, padSilenceSec: 0.25)
        guard !packedGroups.isEmpty else { return [] }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miarec_sv_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        struct ClipMeta {
            let path: String
            let filename: String
            let timelineMap: CompactTimelineMap
            let duration: Double
        }

        var clips: [ClipMeta] = []
        clips.reserveCapacity(packedGroups.count)
        let padSamples = Int(sr * 0.25)

        for (i, group) in packedGroups.enumerated() {
            var outSamples: [Float] = []
            var pieces: [CompactTimelineMap.Piece] = []
            for (gIdx, seg) in group.enumerated() {
                let sIdx = max(0, min(totalSamples, Int(seg.start * sr)))
                let eIdx = max(sIdx, min(totalSamples, Int(seg.end * sr)))
                guard eIdx - sIdx >= Int(sr * 0.08) else { continue }
                let compactStart = Double(outSamples.count) / sr
                outSamples.append(contentsOf: audio.samples[sIdx..<eIdx])
                let compactEnd = Double(outSamples.count) / sr
                pieces.append(CompactTimelineMap.Piece(
                    compactStart: compactStart,
                    compactEnd: compactEnd,
                    originalStart: Double(sIdx) / sr,
                    originalEnd: Double(eIdx) / sr
                ))
                if gIdx < group.count - 1 && padSamples > 0 {
                    outSamples.append(contentsOf: repeatElement(0, count: padSamples))
                }
            }
            guard !pieces.isEmpty, outSamples.count >= Int(sr * 0.12) else { continue }
            let name = String(format: "chunk_%04d.wav", i)
            let url = tempDir.appendingPathComponent(name)
            try AudioDSP.writeMonoWAV(samples: outSamples, sampleRate: sr, to: url, bitDepth: 16)
            clips.append(ClipMeta(
                path: url.path,
                filename: name,
                timelineMap: CompactTimelineMap(pieces: pieces),
                duration: Double(outSamples.count) / sr
            ))
        }
        guard !clips.isEmpty else { return [] }

        // Sort clips by duration so each small batch has near-identical tensor length (zero padding waste)
        clips.sort { $0.duration < $1.duration }

        let numThreads = 4
        let batchSize = 4
        let maxConcurrent = 2

        let metaByFilename = Dictionary(clips.map { ($0.filename, $0) }, uniquingKeysWith: { a, _ in a })
        @Sendable func segments(from utterances: [SenseVoiceUtterance]) -> [ASRSegment] {
            var segsOut: [ASRSegment] = []
            for utt in utterances {
                let baseName = URL(fileURLWithPath: utt.filename).lastPathComponent
                guard let meta = metaByFilename[baseName] else { continue }
                let compactWords = Self.buildWordTokens(
                    tokens: utt.tokens,
                    timestamps: utt.timestamps,
                    offsetSec: 0.0,
                    clipEndSec: meta.duration
                )
                guard !compactWords.isEmpty else { continue }

                for piece in meta.timelineMap.pieces {
                    let pieceWords = compactWords.compactMap { w -> WordToken? in
                        let mid = (w.startTime + w.endTime) * 0.5
                        guard mid >= piece.compactStart - 0.06 && mid <= piece.compactEnd + 0.06 else { return nil }
                        let ws = max(piece.originalStart, min(piece.originalEnd - 0.02, meta.timelineMap.mapToOriginal(w.startTime)))
                        let we = max(ws + 0.03, min(piece.originalEnd, meta.timelineMap.mapToOriginal(w.endTime)))
                        return WordToken(
                            text: w.text,
                            startTime: ws,
                            endTime: we,
                            confidence: w.confidence,
                            isMuted: false,
                            followedBySentenceBreak: w.followedBySentenceBreak
                        )
                    }
                    guard !pieceWords.isEmpty else { continue }
                    let display = BilingualText.joinTokensForDisplay(pieceWords.map(\.text))
                    segsOut.append(ASRSegment(
                        startTime: pieceWords.first!.startTime,
                        endTime: max(pieceWords.last!.endTime, pieceWords.first!.startTime + 0.05),
                        text: display,
                        words: pieceWords
                    ))
                }
            }
            return segsOut
        }

        if let workerURL = resolved.senseVoiceWorkerURL {
            let args = [modelURL.path, tokensURL.path, language, String(numThreads), String(maxConcurrent), String(batchSize)]
                + clips.map(\.path)
            let total = Double(clips.count)
            do {
                let output = try await runProcess(executable: workerURL, arguments: args) { finished in
                    progress?(min(1, Double(finished) / total))
                }
                let utterances = Self.parseSherpaOutput(output)
                if utterances.count == clips.count {
                    return segments(from: utterances).sorted { $0.startTime < $1.startTime }
                }
            } catch SenseVoiceASRError.cancelled {
                throw SenseVoiceASRError.cancelled
            } catch {
                // Fall through to the slower stock tool
            }
        }

        var batches: [[ClipMeta]] = []
        var bStart = 0
        while bStart < clips.count {
            let bEnd = min(clips.count, bStart + batchSize)
            batches.append(Array(clips[bStart..<bEnd]))
            bStart = bEnd
        }

        let totalBatches = batches.count
        var batchSegments = Array(repeating: [ASRSegment](), count: totalBatches)
        var completed = 0

        try await withThrowingTaskGroup(of: (Int, [ASRSegment]).self) { group in
            var nextIdx = 0

            func enqueueNext() {
                guard nextIdx < totalBatches else { return }
                let idx = nextIdx
                nextIdx += 1
                let batch = batches[idx]
                group.addTask { [weak self] in
                    guard let self else { throw SenseVoiceASRError.cancelled }
                    if self.lock.withLock({ self.isCancelled }) {
                        throw SenseVoiceASRError.cancelled
                    }
                    let args = [
                        "--sense-voice-model=\(modelURL.path)",
                        "--tokens=\(tokensURL.path)",
                        "--sense-voice-use-itn=0",
                        "--sense-voice-language=\(language)",
                        "--num-threads=\(numThreads)"
                    ] + batch.map(\.path)

                    let combinedOutput = try await self.runProcess(executable: cliURL, arguments: args)
                    let utterances = Self.parseSherpaOutput(combinedOutput)

                    return (idx, segments(from: utterances))
                }
            }

            for _ in 0..<min(maxConcurrent, totalBatches) {
                enqueueNext()
            }
            while let (idx, segs) = try await group.next() {
                batchSegments[idx] = segs
                completed += 1
                progress?(Double(completed) / Double(max(1, totalBatches)))
                enqueueNext()
            }
        }

        var allSegments = batchSegments.flatMap { $0 }
        allSegments.sort { $0.startTime < $1.startTime }
        return allSegments
    }

    /// - Parameter onResult: called with the number of results printed so far.
    private func runProcess(
        executable: URL,
        arguments: [String],
        onResult: (@Sendable (Int) -> Void)? = nil
    ) async throws -> String {
        try await Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { throw SenseVoiceASRError.cancelled }

            let process = Process()
            process.executableURL = executable
            process.arguments = arguments

            let alreadyCancelled = self.lock.withLock { () -> Bool in
                let c = self.isCancelled
                if !c { self.activeProcesses.append(process) }
                return c
            }
            if alreadyCancelled {
                throw SenseVoiceASRError.cancelled
            }

            let lines = LineCounter()
            let output = try await ToolProcess.run(process) { chunk in
                // Each result is a path line and a JSON line
                onResult?(lines.add(chunk) / 2)
            }

            let wasCancelled = self.lock.withLock { () -> Bool in
                self.activeProcesses.removeAll { $0 === process }
                return self.isCancelled
            }
            if wasCancelled {
                throw SenseVoiceASRError.cancelled
            }

            let outStr = String(data: output.stdout, encoding: .utf8) ?? ""
            let errStr = String(data: output.stderr, encoding: .utf8) ?? ""
            if output.status != 0 {
                throw SenseVoiceASRError.processFailed(String((errStr + "\n" + outStr).suffix(600)))
            }
            return errStr + "\n" + outStr // sherpa-onnx-offline prints results to stderr on macOS
        }.value
    }

    private final class LineCounter: @unchecked Sendable {
        private var count = 0 // only touched by the one thread reading the output
        func add(_ data: Data) -> Int {
            count += data.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
            return count
        }
    }

    // MARK: - Output Parsing & Subword Merging

    /// Parses `sherpa-onnx-offline` stdout/stderr blocks:
    /// ```
    /// /path/to/seg_00001.wav
    /// ----
    /// num threads: 4
    /// ...
    /// {"lang": "...", "text": "...", "timestamps": [...], "tokens": [...]}
    /// ```
    public static func parseSherpaOutput(_ output: String) -> [SenseVoiceUtterance] {
        struct RawJSON: Decodable {
            let lang: String?
            let event: String?
            let text: String?
            let tokens: [String]?
            let timestamps: [Double]?
        }

        let lines = output.components(separatedBy: .newlines)
        var results: [SenseVoiceUtterance] = []
        var pendingFilenames: [String] = []
        var jsonIdx = 0
        let decoder = JSONDecoder()

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            // Ignore sherpa's echoed command line (which also contains .wav paths)
            if line.contains("parse-options.cc") || line.contains("--sense-voice-model=") {
                continue
            }

            if line.lowercased().hasSuffix(".wav") && !line.contains("{") && !line.hasPrefix("First run") && !line.hasPrefix("Elapsed") {
                pendingFilenames.append(line)
                continue
            }

            if line.hasPrefix("{") && line.hasSuffix("}"), jsonIdx < pendingFilenames.count {
                let fn = pendingFilenames[jsonIdx]
                jsonIdx += 1
                if let data = line.data(using: .utf8),
                   let parsed = try? decoder.decode(RawJSON.self, from: data) {
                    results.append(SenseVoiceUtterance(
                        filename: fn,
                        lang: parsed.lang ?? "",
                        event: parsed.event ?? "",
                        text: parsed.text ?? "",
                        tokens: parsed.tokens ?? [],
                        timestamps: parsed.timestamps ?? []
                    ))
                }
            }
        }
        return results
    }

    /// Merges SenseVoice BPE/SentencePiece subwords (space-prefixed English chunks, single CJK chars)
    /// into monotonic word-level `WordToken`s on the original timeline.
    public static func buildWordTokens(
        tokens: [String],
        timestamps: [Double],
        offsetSec: Double,
        clipEndSec: Double
    ) -> [WordToken] {
        let count = min(tokens.count, timestamps.count)
        guard count > 0 else { return [] }

        var rawItems: [(text: String, start: Double, lastTokStart: Double)] = []
        var curText = ""
        var curStart = 0.0
        var curLastStart = 0.0

        func flush() {
            let cleaned = curText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                rawItems.append((text: cleaned, start: curStart, lastTokStart: curLastStart))
            }
            curText = ""
        }

        for i in 0..<count {
            let tok = tokens[i]
            let ts = max(0, timestamps[i])
            if tok.isEmpty { continue }
            // Skip special control tokens like <|zh|> or <|Speech|>
            if tok.hasPrefix("<|") && tok.hasSuffix("|>") { continue }

            let trimmed = tok.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            // Drop pure punctuation tokens
            if trimmed.allSatisfy({ $0.isPunctuation }) {
                // Keep internal apostrophe inside English contractions (e.g. WE'RE, LET'S)
                if trimmed == "'" && !curText.isEmpty && !BilingualText.containsCJK(curText) {
                    curText += "'"
                    curLastStart = ts
                }
                continue
            }

            if BilingualText.containsCJK(trimmed) {
                flush()
                rawItems.append((text: trimmed, start: ts, lastTokStart: ts))
                continue
            }

            let startsNewWord = tok.hasPrefix(" ") || curText.isEmpty
            let piece = trimmed.lowercased()
            if startsNewWord {
                flush()
                curText = piece
                curStart = ts
                curLastStart = ts
            } else {
                curText += piece
                curLastStart = ts
            }
        }
        flush()

        guard !rawItems.isEmpty else { return [] }

        var words: [WordToken] = []
        words.reserveCapacity(rawItems.count)
        for i in rawItems.indices {
            let item = rawItems[i]
            let absStart = min(clipEndSec - 0.02, offsetSec + item.start)
            let estLastEnd = offsetSec + item.lastTokStart + 0.09
            let absEnd: Double
            if i + 1 < rawItems.count {
                let nextStart = offsetSec + rawItems[i + 1].start
                // Don't stretch a word across a genuine inter-word silence gap
                if nextStart - estLastEnd > 0.25 {
                    absEnd = min(clipEndSec, max(absStart + 0.04, estLastEnd + 0.06))
                } else {
                    absEnd = min(clipEndSec, max(absStart + 0.04, max(estLastEnd, nextStart - 0.01)))
                }
            } else {
                absEnd = min(clipEndSec, max(absStart + 0.05, estLastEnd + 0.08))
            }

            words.append(WordToken(
                text: item.text,
                startTime: max(offsetSec, absStart),
                endTime: max(max(offsetSec, absStart) + 0.03, absEnd),
                confidence: 0.90,
                isMuted: false,
                followedBySentenceBreak: (i == rawItems.count - 1)
            ))
        }
        return words
    }

    private static func splitLongSpeechSegments(
        _ segs: [SpeechSegment],
        maxDuration: Double
    ) -> [SpeechSegment] {
        var out: [SpeechSegment] = []
        for s in segs {
            if s.duration <= maxDuration {
                out.append(s)
            } else {
                var cur = s.start
                while cur < s.end - 0.1 {
                    let end = min(s.end, cur + maxDuration)
                    out.append(SpeechSegment(start: cur, end: end))
                    cur = end
                }
            }
        }
        return out
    }

    private static func packSegmentsIntoUniformChunks(
        _ segs: [SpeechSegment],
        targetChunkSec: Double,
        padSilenceSec: Double
    ) -> [[SpeechSegment]] {
        var groups: [[SpeechSegment]] = []
        var current: [SpeechSegment] = []
        var currentDur = 0.0

        for s in segs {
            let addDur = current.isEmpty ? s.duration : (padSilenceSec + s.duration)
            if !current.isEmpty && currentDur + addDur > targetChunkSec {
                groups.append(current)
                current = [s]
                currentDur = s.duration
            } else {
                current.append(s)
                currentDur += addDur
            }
        }
        if !current.isEmpty {
            groups.append(current)
        }
        return groups
    }

    private static func chunkDuration(total: Double, maxDuration: Double) -> [(start: Double, end: Double)] {
        guard total > 0 else { return [] }
        var out: [(Double, Double)] = []
        var cur = 0.0
        while cur < total - 0.1 {
            let end = min(total, cur + maxDuration)
            out.append((cur, end))
            cur = end
        }
        return out
    }
}
