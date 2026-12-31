import Foundation

public struct SpeechSegment: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public var duration: Double {
        max(0, end - start)
    }
}

public enum SileroVADError: LocalizedError {
    case toolsMissing
    case processFailed(String)

    public var errorDescription: String? {
        switch self {
        case .toolsMissing: return "未找到本地 Silero VAD 组件或模型文件"
        case .processFailed(let msg): return "语音活动检测失败：\(msg)"
        }
    }
}

public final class SileroVADService {
    private static let segmentRegex = try! NSRegularExpression(
        pattern: #"Speech segment\s+\d+:\s*start\s*=\s*([0-9.]+),\s*end\s*=\s*([0-9.]+)"#
    )

    public init() {}

    /// Runs bundled `whisper-vad-speech-segments` on a 16kHz mono WAV file.
    /// Note: verified against whisper.cpp v1.9.6 that output timestamps are in **centiseconds** (1/100 s).
    public func detectSpeechSegments(
        wav16kURL: URL,
        tools: BundledTools? = nil,
        threshold: Float = 0.45,
        minSpeechDurationMs: Int = 180,
        minSilenceDurationMs: Int = 350,
        speechPadMs: Int = 80
    ) async throws -> [SpeechSegment] {
        guard let resolved = tools ?? BundledTools.locate() else {
            throw SileroVADError.toolsMissing
        }

        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = resolved.vadCLIURL
            process.arguments = [
                "-f", wav16kURL.path,
                "-vm", resolved.vadModelURL.path,
                "-vt", String(format: "%.2f", threshold),
                "-vspd", String(minSpeechDurationMs),
                "-vsd", String(minSilenceDurationMs),
                "-vp", String(speechPadMs),
                "-t", "1", // the model is tiny: more threads only wait on each other and take over twice as long
                "-np"
            ]

            let result = try await ToolProcess.run(process)
            let output = String(data: result.stdout, encoding: .utf8) ?? ""
            let stderr = String(data: result.stderr, encoding: .utf8) ?? ""

            guard result.status == 0 else {
                throw SileroVADError.processFailed(stderr.isEmpty ? output : stderr)
            }

            return Self.parseSegments(from: output)
        }.value
    }

    public static func parseSegments(from output: String) -> [SpeechSegment] {
        let range = NSRange(output.startIndex..., in: output)
        let matches = segmentRegex.matches(in: output, range: range)
        return matches.compactMap { match in
            guard let sRange = Range(match.range(at: 1), in: output),
                  let eRange = Range(match.range(at: 2), in: output),
                  let startCS = Double(output[sRange]),
                  let endCS = Double(output[eRange]),
                  endCS > startCS else {
                return nil
            }
            // whisper-vad-speech-segments v1.9.6 emits centiseconds
            return SpeechSegment(start: startCS / 100.0, end: endCS / 100.0)
        }
    }

    /// Merges adjacent speech segments separated by less than `maxGap` seconds.
    public static func mergeCloseSegments(_ segments: [SpeechSegment], maxGap: Double = 0.25) -> [SpeechSegment] {
        let sorted = segments.sorted { $0.start < $1.start }
        var merged: [SpeechSegment] = []
        for seg in sorted {
            if let last = merged.last, seg.start - last.end <= maxGap {
                merged[merged.count - 1].end = max(last.end, seg.end)
            } else {
                merged.append(seg)
            }
        }
        return merged
    }
}
