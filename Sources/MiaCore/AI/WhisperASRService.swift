import Foundation

public struct ASRSegment: Codable, Equatable, Sendable {
    public var startTime: Double
    public var endTime: Double
    public var text: String
    public var words: [WordToken]

    public init(startTime: Double, endTime: Double, text: String, words: [WordToken]) {
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.words = words
    }
}

public enum WhisperASRError: LocalizedError {
    case toolsMissing
    case cancelled
    case processFailed(String)
    case jsonParseFailed(String)

    public var errorDescription: String? {
        switch self {
        case .toolsMissing: return "未找到本地 Whisper 模型或执行文件"
        case .cancelled: return "已取消 AI 识别"
        case .processFailed(let msg): return "语音识别失败：\(msg)"
        case .jsonParseFailed(let msg): return "解析识别结果失败：\(msg)"
        }
    }
}

/// Deterministic timeline mapping from a VAD-compacted WAV back to the exact original recording timeline.
public struct CompactTimelineMap: Sendable {
    public struct Piece: Sendable {
        public let compactStart: Double
        public let compactEnd: Double
        public let originalStart: Double
        public let originalEnd: Double
    }

    public let pieces: [Piece]

    public func mapToOriginal(_ compactTime: Double) -> Double {
        guard !pieces.isEmpty else { return compactTime }
        for piece in pieces {
            if compactTime <= piece.compactEnd {
                let local = max(0, compactTime - piece.compactStart)
                return min(piece.originalEnd, piece.originalStart + local)
            }
        }
        return pieces.last!.originalEnd
    }

    public func splitSegmentByOriginalGaps(
        compactStart: Double,
        compactEnd: Double
    ) -> [(compactStart: Double, compactEnd: Double, originalStart: Double, originalEnd: Double)] {
        pieces.compactMap { piece in
            let cs = max(compactStart, piece.compactStart)
            let ce = min(compactEnd, piece.compactEnd)
            guard ce > cs + 0.02 else { return nil }
            let os = piece.originalStart + (cs - piece.compactStart)
            let oe = piece.originalStart + (ce - piece.compactStart)
            return (cs, ce, os, oe)
        }
    }
}

public final class WhisperASRService {
    private let lock = NSLock()
    private var activeProcess: Process?
    private var isCancelled = false

    public init() {}

    public func cancel() {
        let proc: Process? = lock.withLock {
            isCancelled = true
            return activeProcess
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    /// Transcribes a 16kHz mono WAV using Silero VAD compaction + single `whisper-cli` Metal pass
    /// with cross-attention DTW word timestamps (`-nfa -dtw large.v3.turbo`) and `-mc 0` anti-loop.
    public func transcribe(
        wav16kURL: URL,
        vadSegments: [SpeechSegment]? = nil,
        language: String = "auto",
        prompt: String? = nil,
        tools: BundledTools? = nil,
        progress: ((Double) -> Void)? = nil
    ) async throws -> [ASRSegment] {
        guard let resolved = tools ?? BundledTools.locate() else {
            throw WhisperASRError.toolsMissing
        }

        lock.withLock {
            isCancelled = false
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miarec_whisper_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var inputForWhisper = wav16kURL
        var timelineMap: CompactTimelineMap?

        if let segs = vadSegments, !segs.isEmpty {
            let compactedURL = tempDir.appendingPathComponent("compact16k.wav")
            let built = try Self.buildCompactedWAV(from: wav16kURL, segments: segs, to: compactedURL, padSilenceSec: 0.25)
            inputForWhisper = compactedURL
            timelineMap = built
        }

        let outputPrefix = tempDir.appendingPathComponent("whisper_out")
        let jsonURL = tempDir.appendingPathComponent("whisper_out.json")
        let perfCores = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 1))

        var args: [String] = [
            "-m", resolved.whisperModelURL.path,
            "-f", inputForWhisper.path,
            "-l", language,
            "-mc", "0",
            "-nfa",
            "-dtw", "large.v3.turbo",
            "-ojf",
            "-of", outputPrefix.path,
            "-pp",
            "-t", String(perfCores)
        ]

        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = String(prompt.prefix(220))
            args.append(contentsOf: ["--prompt", trimmed])
        }

        let exitCode: Int32 = try await Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { throw WhisperASRError.cancelled }

            let process = Process()
            process.executableURL = resolved.whisperCLIURL
            process.arguments = args

            let errPipe = Pipe()
            let outPipe = Pipe()
            process.standardError = errPipe
            process.standardOutput = outPipe

            let progressRegex = try! NSRegularExpression(pattern: #"progress\s*=\s*(\d+)\s*%"#)
            final class LockedLogBuffer: @unchecked Sendable {
                private let lock = NSLock()
                private var value = ""
                func append(_ chunk: String) {
                    lock.withLock {
                        value += chunk
                        if value.count > 4000 {
                            value = String(value.suffix(2000))
                        }
                    }
                }
                func tail(_ count: Int) -> String {
                    lock.withLock { String(value.suffix(count)) }
                }
            }
            let errBuffer = LockedLogBuffer()

            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                errBuffer.append(text)
                let range = NSRange(text.startIndex..., in: text)
                if let match = progressRegex.matches(in: text, range: range).last,
                   let pctRange = Range(match.range(at: 1), in: text),
                   let pct = Double(text[pctRange]) {
                    let frac = max(0, min(1, pct / 100.0))
                    progress?(frac)
                }
            }

            let alreadyCancelled = self.lock.withLock { () -> Bool in
                let c = self.isCancelled
                self.activeProcess = process
                return c
            }

            if alreadyCancelled {
                errPipe.fileHandleForReading.readabilityHandler = nil
                throw WhisperASRError.cancelled
            }

            try process.run()
            _ = outPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            errPipe.fileHandleForReading.readabilityHandler = nil

            let wasCancelled = self.lock.withLock { () -> Bool in
                let c = self.isCancelled
                self.activeProcess = nil
                return c
            }

            if wasCancelled {
                throw WhisperASRError.cancelled
            }
            if process.terminationStatus != 0 {
                let msg = errBuffer.tail(600)
                throw WhisperASRError.processFailed(msg)
            }
            return process.terminationStatus
        }.value

        _ = exitCode
        guard FileManager.default.fileExists(atPath: jsonURL.path) else {
            throw WhisperASRError.jsonParseFailed("未生成 JSON 输出文件")
        }

        let jsonData = try Data(contentsOf: jsonURL)
        let rawSegments = try Self.parseWhisperJSON(data: jsonData)
        if let timelineMap {
            return Self.remapSegments(rawSegments, using: timelineMap)
        }
        return rawSegments
    }

    /// Transcribes multiple 16kHz mono WAVs in a SINGLE `whisper-cli` invocation (single ~540ms model load).
    /// A clip without a readable result is nil.
    /// Passes `-f url1 -f url2 ... -ojf` WITHOUT `-of` so `whisper-cli` emits `<wav>.json` per clip.
    public func transcribeBatch(
        wav16kURLs: [URL],
        language: String = "auto",
        prompt: String? = nil,
        enableDTW: Bool = true,
        tools: BundledTools? = nil
    ) async throws -> [[ASRSegment]?] {
        guard !wav16kURLs.isEmpty else { return [] }
        guard let resolved = tools ?? BundledTools.locate() else {
            throw WhisperASRError.toolsMissing
        }

        try Task.checkCancellation()
        lock.withLock { isCancelled = false }

        // Remove any stale <wav>.json siblings before invoking whisper-cli
        let jsonURLs = wav16kURLs.map { URL(fileURLWithPath: $0.path + ".json") }
        for j in jsonURLs {
            try? FileManager.default.removeItem(at: j)
        }

        let perfCores = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 1))
        var args: [String] = [
            "-m", resolved.whisperModelURL.path,
            "-l", language,
            "-mc", "0",
            "-ojf",
            "-t", String(perfCores)
        ]
        if enableDTW {
            args.append(contentsOf: ["-nfa", "-dtw", "large.v3.turbo"])
        }
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["--prompt", String(prompt.prefix(220))])
        }
        for url in wav16kURLs {
            args.append(contentsOf: ["-f", url.path])
        }

        let run = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { throw WhisperASRError.cancelled }

            let process = Process()
            process.executableURL = resolved.whisperCLIURL
            process.arguments = args

            let alreadyCancelled = self.lock.withLock { () -> Bool in
                let c = self.isCancelled
                self.activeProcess = process
                return c
            }
            if alreadyCancelled {
                throw WhisperASRError.cancelled
            }

            let output = try await ToolProcess.run(process)

            let wasCancelled = self.lock.withLock { () -> Bool in
                let c = self.isCancelled
                self.activeProcess = nil
                return c
            }
            if wasCancelled {
                throw WhisperASRError.cancelled
            }
            if output.status != 0 {
                let msg = String((String(data: output.stderr, encoding: .utf8) ?? "").suffix(600))
                throw WhisperASRError.processFailed(msg)
            }
        }
        try await withTaskCancellationHandler { try await run.value } onCancel: { cancel() }

        var results: [[ASRSegment]?] = []
        results.reserveCapacity(wav16kURLs.count)
        for j in jsonURLs {
            if let data = try? Data(contentsOf: j),
               let parsed = try? Self.parseWhisperJSON(data: data) {
                results.append(.some(parsed))
            } else {
                results.append(nil)
            }
            try? FileManager.default.removeItem(at: j)
        }
        return results
    }

    public static func buildCompactedWAV(
        from inputURL: URL,
        segments: [SpeechSegment],
        to outputURL: URL,
        padSilenceSec: Double = 0.25
    ) throws -> CompactTimelineMap {
        let data = try AudioDSP.readMonoFloatSamples(from: inputURL)
        let sr = data.sampleRate
        let padSamples = Int(sr * padSilenceSec)
        let total = data.samples.count

        var outSamples: [Float] = []
        var pieces: [CompactTimelineMap.Piece] = []

        for seg in segments.sorted(by: { $0.start < $1.start }) {
            let sIdx = max(0, min(total, Int(seg.start * sr)))
            let eIdx = max(sIdx, min(total, Int(seg.end * sr)))
            guard eIdx > sIdx else { continue }

            let compactStart = Double(outSamples.count) / sr
            outSamples.append(contentsOf: data.samples[sIdx..<eIdx])
            let compactEnd = Double(outSamples.count) / sr

            pieces.append(CompactTimelineMap.Piece(
                compactStart: compactStart,
                compactEnd: compactEnd,
                originalStart: Double(sIdx) / sr,
                originalEnd: Double(eIdx) / sr
            ))

            if padSamples > 0 {
                outSamples.append(contentsOf: repeatElement(0, count: padSamples))
            }
        }

        try AudioDSP.writeMonoWAV(samples: outSamples, sampleRate: sr, to: outputURL, bitDepth: 16)
        return CompactTimelineMap(pieces: pieces)
    }

    public static func parseWhisperJSON(data: Data) throws -> [ASRSegment] {
        struct RawOffsets: Decodable {
            let from: Int
            let to: Int
        }
        struct RawToken: Decodable {
            let text: String
            let offsets: RawOffsets
            let p: Double?
            let t_dtw: Int?
        }
        struct RawSeg: Decodable {
            let offsets: RawOffsets
            let text: String
            let tokens: [RawToken]?
        }
        struct RawRoot: Decodable {
            let transcription: [RawSeg]?
        }

        let root: RawRoot
        do {
            root = try JSONDecoder().decode(RawRoot.self, from: data)
        } catch {
            throw WhisperASRError.jsonParseFailed(error.localizedDescription)
        }

        guard let list = root.transcription else { return [] }

        return list.compactMap { seg in
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }

            let segStart = Double(seg.offsets.from) / 1000.0
            let segEnd = max(segStart + 0.05, Double(seg.offsets.to) / 1000.0)
            let tokens = mergeWordTokens(from: seg.tokens ?? [], segStart: segStart, segEnd: segEnd)

            return ASRSegment(
                startTime: segStart,
                endTime: segEnd,
                text: text,
                words: tokens
            )
        }

        func isSentenceBreakPunctuation(_ s: String) -> Bool {
            s.contains(where: { ".?!。？！".contains($0) })
        }

        func mergeWordTokens(from rawTokens: [RawToken], segStart: Double, segEnd: Double) -> [WordToken] {
            var words: [WordToken] = []
            var latinWord = ""
            var latinStart = 0.0
            var latinEnd = 0.0
            var latinProbs: [Double] = []
            var prevWordEnd: Double? = nil

            func flushLatin() {
                let cleaned = latinWord.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    let conf = latinProbs.isEmpty ? 1.0 : (latinProbs.reduce(0, +) / Double(latinProbs.count))
                    let safeEnd = max(segStart + 0.04, latinEnd)
                    // Preserve genuine silence gaps before a word; only fall back to prevWordEnd if token start is missing/invalid
                    let candidateStart: Double
                    if let p = prevWordEnd {
                        candidateStart = (latinStart > p && latinStart < safeEnd) ? latinStart : p
                    } else {
                        candidateStart = latinStart
                    }
                    let safeStart = max(segStart, min(safeEnd - 0.03, candidateStart))
                    words.append(WordToken(
                        text: cleaned,
                        startTime: safeStart,
                        endTime: safeEnd,
                        confidence: conf,
                        isMuted: false,
                        followedBySentenceBreak: false
                    ))
                    prevWordEnd = safeEnd
                }
                latinWord = ""
                latinProbs = []
            }

            func markSentenceBreakOnLastWord() {
                if !words.isEmpty {
                    words[words.count - 1].followedBySentenceBreak = true
                }
            }

            let isNumber = { (s: String) in !s.isEmpty && s.allSatisfy { $0.isASCII && $0.isNumber } }
            for (ti, tok) in rawTokens.enumerated() {
                let t = tok.text
                // A decimal point between digits ("3" "." "5") is part of the number, not the end of a sentence
                if t == ".", isNumber(latinWord), ti + 1 < rawTokens.count, let next = rawTokens[ti + 1].text.first, next.isASCII, next.isNumber {
                    latinWord += "."
                    continue
                }
                if t.hasPrefix("[_") && t.hasSuffix("]") { continue }
                if t.isEmpty { continue }

                let tokOffsetStart = max(segStart, Double(tok.offsets.from) / 1000.0)
                let tokOffsetEnd = max(tokOffsetStart + 0.02, min(segEnd + 0.25, Double(tok.offsets.to) / 1000.0))
                // Cross-attention DTW end timestamp (verified in centiseconds on whisper.cpp v1.9.6)
                let dtwEnd: Double? = {
                    guard let d = tok.t_dtw, d > 0 else { return nil }
                    let sec = Double(d) / 100.0
                    guard sec >= segStart - 0.10 && sec <= segEnd + 0.50 else { return nil }
                    return sec
                }()
                let tStart = tokOffsetStart
                let tEnd = max(tStart + 0.02, dtwEnd ?? tokOffsetEnd)
                let prob = tok.p ?? 1.0

                let trimmed = t.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }

                if trimmed.allSatisfy({ $0.isPunctuation }) {
                    flushLatin()
                    if isSentenceBreakPunctuation(trimmed) {
                        markSentenceBreakOnLastWord()
                    }
                    // Advance previous word end slightly only when punctuation carries a clean DTW end
                    if let dtwEnd, !words.isEmpty, dtwEnd > words[words.count - 1].endTime, dtwEnd - words[words.count - 1].endTime <= 0.45 {
                        words[words.count - 1].endTime = dtwEnd
                        prevWordEnd = dtwEnd
                    }
                    continue
                }

                // Handle trailing sentence punctuation attached to a token (e.g. "river." or "word?")
                var core = trimmed
                var hadBreak = false
                while let last = core.last, last.isPunctuation {
                    if isSentenceBreakPunctuation(String(last)) {
                        hadBreak = true
                    }
                    core.removeLast()
                }
                while let first = core.first, first.isPunctuation {
                    core.removeFirst()
                }
                if core.isEmpty {
                    flushLatin()
                    if hadBreak { markSentenceBreakOnLastWord() }
                    continue
                }

                if BilingualText.containsCJK(core) {
                    flushLatin()
                    let safeEnd = max(segStart + 0.04, tEnd)
                    let candidateStart: Double
                    if let p = prevWordEnd {
                        candidateStart = (tStart > p && tStart < safeEnd) ? tStart : p
                    } else {
                        candidateStart = tStart
                    }
                    let safeStart = max(segStart, min(safeEnd - 0.03, candidateStart))
                    words.append(WordToken(
                        text: core,
                        startTime: safeStart,
                        endTime: safeEnd,
                        confidence: prob,
                        isMuted: false,
                        followedBySentenceBreak: hadBreak
                    ))
                    prevWordEnd = safeEnd
                    continue
                }

                let startsNewWord = t.hasPrefix(" ") || latinWord.isEmpty
                if startsNewWord {
                    flushLatin()
                    latinWord = core
                    latinStart = tStart
                    latinEnd = tEnd
                    latinProbs = [prob]
                } else {
                    latinWord += core
                    latinEnd = max(latinEnd, tEnd)
                    latinProbs.append(prob)
                }
                if hadBreak {
                    flushLatin()
                    markSentenceBreakOnLastWord()
                }
            }
            flushLatin()
            // Preserve Whisper's segment-level end boundary only when DTW didn't already give a sharp end
            if !words.isEmpty {
                let lastIdx = words.count - 1
                let hasSharpDTW = rawTokens.last(where: { !$0.text.hasPrefix("[_") && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty })?.t_dtw.map({ $0 > 0 }) ?? false
                if !hasSharpDTW {
                    words[lastIdx].endTime = max(words[lastIdx].endTime, min(segEnd, words[lastIdx].endTime + 0.90))
                }
            }
            return words
        }
    }

    public static func remapSegments(_ segments: [ASRSegment], using map: CompactTimelineMap) -> [ASRSegment] {
        var remapped: [ASRSegment] = []

        for seg in segments {
            let pieces = map.splitSegmentByOriginalGaps(compactStart: seg.startTime, compactEnd: seg.endTime)
            if pieces.isEmpty {
                let os = map.mapToOriginal(seg.startTime)
                let oe = max(os + 0.05, map.mapToOriginal(seg.endTime))
                let words = seg.words.map { w in
                    WordToken(
                        text: w.text,
                        startTime: map.mapToOriginal(w.startTime),
                        endTime: max(map.mapToOriginal(w.startTime) + 0.03, map.mapToOriginal(w.endTime)),
                        confidence: w.confidence,
                        isMuted: w.isMuted,
                        followedBySentenceBreak: w.followedBySentenceBreak
                    )
                }
                remapped.append(ASRSegment(startTime: os, endTime: oe, text: seg.text, words: words))
                continue
            }

            if pieces.count == 1 || seg.words.isEmpty {
                let p = pieces.first!
                let clampedEnd = pieces.last!.originalEnd
                var words = seg.words.map { w in
                    let ws = max(p.originalStart, map.mapToOriginal(w.startTime))
                    let we = max(ws + 0.03, min(clampedEnd, map.mapToOriginal(w.endTime)))
                    return WordToken(
                        text: w.text,
                        startTime: ws,
                        endTime: we,
                        confidence: w.confidence,
                        isMuted: w.isMuted,
                        followedBySentenceBreak: w.followedBySentenceBreak
                    )
                }
                if !words.isEmpty {
                    let lastIdx = words.count - 1
                    words[lastIdx].endTime = max(words[lastIdx].endTime, min(clampedEnd, words[lastIdx].endTime + 0.25))
                }
                remapped.append(ASRSegment(
                    startTime: p.originalStart,
                    endTime: clampedEnd,
                    text: seg.text,
                    words: words
                ))
                continue
            }

            for piece in pieces {
                var pieceWords = seg.words.filter { w in
                    let mid = (w.startTime + w.endTime) * 0.5
                    return mid >= piece.compactStart - 0.08 && mid <= piece.compactEnd + 0.08
                }.map { w in
                    let ws = max(piece.originalStart, map.mapToOriginal(w.startTime))
                    let we = max(ws + 0.03, min(piece.originalEnd, map.mapToOriginal(w.endTime)))
                    return WordToken(
                        text: w.text,
                        startTime: ws,
                        endTime: we,
                        confidence: w.confidence,
                        isMuted: w.isMuted,
                        followedBySentenceBreak: w.followedBySentenceBreak
                    )
                }
                if !pieceWords.isEmpty {
                    let lastIdx = pieceWords.count - 1
                    pieceWords[lastIdx].endTime = max(pieceWords[lastIdx].endTime, min(piece.originalEnd, pieceWords[lastIdx].endTime + 0.25))
                }
                let text = BilingualText.joinTokensForDisplay(pieceWords.map(\.text))
                guard !text.isEmpty else { continue }
                remapped.append(ASRSegment(
                    startTime: piece.originalStart,
                    endTime: piece.originalEnd,
                    text: text,
                    words: pieceWords
                ))
            }
        }
        return remapped
    }

    /// Builds a balanced script-derived initial prompt matching the actual language mix
    /// (plus unique CJK key characters/terms so Whisper transcribes code-switched Chinese accurately).
    public static func buildBilingualPrompt(from project: Project) -> String {
        let lines = project.spokenLines
        guard !lines.isEmpty else { return "" }

        // Collect unique short CJK terms from the script (great for teaching videos explaining Chinese words in English)
        var seenCJK = Set<String>()
        var cjkTerms: [String] = []
        for line in lines {
            for tok in BilingualText.tokenize(line.spokenText) where tok.count == 1 && (tok.unicodeScalars.first.map(BilingualText.isCJK) ?? false) {
                if seenCJK.insert(tok).inserted {
                    cjkTerms.append(tok)
                }
            }
            if cjkTerms.count >= 24 { break }
        }

        let opening = lines.prefix(4).map { $0.spokenText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        var prompt = opening
        if !cjkTerms.isEmpty {
            let cjkHint = cjkTerms.joined(separator: ", ")
            let maxOpening = max(60, 200 - cjkHint.count)
            if prompt.count > maxOpening {
                let cut = String(prompt.prefix(maxOpening))
                if let lastSpace = cut.lastIndex(of: " ") {
                    prompt = String(cut[..<lastSpace])
                } else {
                    prompt = cut
                }
            }
            prompt = "\(prompt) \(cjkHint)"
        }
        return String(prompt.prefix(210))
    }
}
