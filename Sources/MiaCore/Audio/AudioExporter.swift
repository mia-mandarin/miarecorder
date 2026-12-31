import AVFoundation
import Foundation

public struct SubtitleCue: Equatable, Sendable {
    public var index: Int
    public var startTime: Double
    public var endTime: Double
    public var text: String

    public init(index: Int, startTime: Double, endTime: Double, text: String) {
        self.index = index
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
    }
}

public struct RenderedTimeline: Sendable {
    public var audio: [Float]
    public var sampleRate: Double
    public var cues: [SubtitleCue]

    public var duration: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(audio.count) / sampleRate
    }
}

public enum ExportMode: String, CaseIterable, Identifiable, Sendable {
    case combined
    case splitByChapter

    public var id: String { rawValue }
}

public struct ExportRequest: Sendable {
    public var format: ExportFormat
    public var mode: ExportMode
    public var includeSRT: Bool
    public var destinationURL: URL

    public init(format: ExportFormat, mode: ExportMode, includeSRT: Bool, destinationURL: URL) {
        self.format = format
        self.mode = mode
        self.includeSRT = includeSRT
        self.destinationURL = destinationURL
    }
}

public struct ExportResult: Sendable {
    public var outputFiles: [URL]
    public var totalDuration: Double
    public var measuredLUFS: Double
}

public enum AudioExporterError: LocalizedError {
    case nothingToExport
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .nothingToExport: return "没有可导出的已选音频片段"
        case .encodingFailed(let msg): return "导出编码失败：\(msg)"
        }
    }
}

public enum AudioExporter {
    public static func renderLinesAudio(
        lines: [ScriptLine],
        sessions: [RecordingSession],
        polish: PolishSettings,
        sessionURLProvider: (RecordingSession) -> URL
    ) -> RenderedTimeline {
        let sessionMap = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        var audioCache: [UUID: AudioBufferData] = [:]
        var sampleRate = 48000.0

        var segments: [(samples: [Float], pauseAfterSamples: Int)] = []
        var cueTexts: [String] = []

        for line in lines where !line.isExcluded && !line.isNoteOnly {
            guard let take = line.selectedTake,
                  let session = sessionMap[take.sessionId] else { continue }

            let buffer: AudioBufferData
            if let cached = audioCache[session.id] {
                buffer = cached
            } else {
                let url = sessionURLProvider(session)
                guard let loaded = try? AudioDSP.readMonoFloatSamples(from: url) else { continue }
                audioCache[session.id] = loaded
                buffer = loaded
            }

            sampleRate = buffer.sampleRate
            let clean = AudioDSP.extractCleanTakeSamples(
                take: take,
                sessionSamples: buffer.samples,
                sampleRate: buffer.sampleRate,
                crossfadeMs: polish.crossfadeMs
            )
            guard !clean.isEmpty else { continue }

            let pauseMs = line.customPauseAfterMs ?? polish.interSentencePauseMs
            let pauseSamples = max(0, Int(sampleRate * Double(pauseMs) / 1000.0))
            segments.append((samples: clean, pauseAfterSamples: pauseSamples))
            cueTexts.append(line.subtitleText)
        }

        guard !segments.isEmpty else {
            return RenderedTimeline(audio: [], sampleRate: sampleRate, cues: [])
        }

        let spliced = AudioDSP.spliceSegments(segments: segments)
        var processed = spliced.audio

        if polish.enableDenoise {
            processed = AudioDSP.applyHighPassFilter(samples: processed, sampleRate: sampleRate, cutoffHz: 80.0)
            processed = AudioDSP.applyLightDenoise(samples: processed, sampleRate: sampleRate)
        }
        if polish.enableLoudnessNorm {
            processed = AudioDSP.normalizeLoudness(
                samples: processed,
                sampleRate: sampleRate,
                targetLUFS: polish.targetLUFS,
                truePeakLimitDB: -1.0
            )
        }

        var cues: [SubtitleCue] = []
        for (idx, range) in spliced.ranges.enumerated() {
            let text = cueTexts[idx]
            guard !text.isEmpty else { continue }
            cues.append(SubtitleCue(
                index: cues.count + 1,
                startTime: Double(range.start) / sampleRate,
                endTime: Double(range.end) / sampleRate,
                text: text
            ))
        }

        return RenderedTimeline(audio: processed, sampleRate: sampleRate, cues: cues)
    }

    public static func export(
        project: Project,
        request: ExportRequest,
        sessionURLProvider: (RecordingSession) -> URL
    ) throws -> ExportResult {
        var createdFiles: [URL] = []
        var totalDuration = 0.0
        var lastLUFS = -70.0

        switch request.mode {
        case .combined:
            let timeline = renderLinesAudio(
                lines: project.allLines,
                sessions: project.sessions,
                polish: project.polishSettings,
                sessionURLProvider: sessionURLProvider
            )
            guard !timeline.audio.isEmpty else {
                throw AudioExporterError.nothingToExport
            }
            try writeAudioFile(
                samples: timeline.audio,
                sampleRate: timeline.sampleRate,
                format: request.format,
                to: request.destinationURL
            )
            createdFiles.append(request.destinationURL)
            totalDuration = timeline.duration
            lastLUFS = AudioDSP.measureIntegratedLUFS(samples: timeline.audio, sampleRate: timeline.sampleRate)

            if request.includeSRT {
                let srtURL = request.destinationURL.deletingPathExtension().appendingPathExtension("srt")
                try formatSRT(cues: timeline.cues).write(to: srtURL, atomically: true, encoding: .utf8)
                createdFiles.append(srtURL)
            }

        case .splitByChapter:
            let folder = request.destinationURL
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            var exportedAny = false
            for (idx, chapter) in project.chapters.enumerated() {
                let timeline = renderLinesAudio(
                    lines: chapter.lines,
                    sessions: project.sessions,
                    polish: project.polishSettings,
                    sessionURLProvider: sessionURLProvider
                )
                guard !timeline.audio.isEmpty else { continue }
                exportedAny = true

                let filename = chapter.suggestedExportFilename(index: idx, format: request.format)
                let fileURL = folder.appendingPathComponent(filename)
                try writeAudioFile(
                    samples: timeline.audio,
                    sampleRate: timeline.sampleRate,
                    format: request.format,
                    to: fileURL
                )
                createdFiles.append(fileURL)
                totalDuration += timeline.duration
                lastLUFS = AudioDSP.measureIntegratedLUFS(samples: timeline.audio, sampleRate: timeline.sampleRate)

                if request.includeSRT {
                    let srtURL = fileURL.deletingPathExtension().appendingPathExtension("srt")
                    try formatSRT(cues: timeline.cues).write(to: srtURL, atomically: true, encoding: .utf8)
                    createdFiles.append(srtURL)
                }
            }
            if !exportedAny {
                throw AudioExporterError.nothingToExport
            }
        }

        return ExportResult(outputFiles: createdFiles, totalDuration: totalDuration, measuredLUFS: lastLUFS)
    }

    public static func formatSRT(cues: [SubtitleCue]) -> String {
        cues.enumerated().map { idx, cue in
            let start = formatSRTTimestamp(cue.startTime)
            let end = formatSRTTimestamp(max(cue.startTime + 0.05, cue.endTime))
            return "\(idx + 1)\n\(start) --> \(end)\n\(cue.text)\n"
        }.joined(separator: "\n")
    }

    private static func formatSRTTimestamp(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let totalMs = Int((clamped * 1000.0).rounded())
        let ms = totalMs % 1000
        let totalSec = totalMs / 1000
        let s = totalSec % 60
        let m = (totalSec / 60) % 60
        let h = totalSec / 3600
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    private static func writeAudioFile(
        samples: [Float],
        sampleRate: Double,
        format: ExportFormat,
        to url: URL
    ) throws {
        switch format {
        case .wav:
            try AudioDSP.writeMonoWAV(samples: samples, sampleRate: sampleRate, to: url, bitDepth: 24)
        case .m4a:
            let tempWAV = FileManager.default.temporaryDirectory
                .appendingPathComponent("miarec_export_\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: tempWAV) }
            try AudioDSP.writeMonoWAV(samples: samples, sampleRate: sampleRate, to: tempWAV, bitDepth: 24)
            try encodeWAVToM4A(wavURL: tempWAV, outputURL: url)
        }
    }

    private static func encodeWAVToM4A(wavURL: URL, outputURL: URL) throws {
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let asset = AVURLAsset(url: wavURL)
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw AudioExporterError.encodingFailed("无法创建 M4A 导出会话")
        }
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .m4a

        let sem = DispatchSemaphore(value: 0)
        exportSession.exportAsynchronously {
            sem.signal()
        }
        sem.wait()

        if exportSession.status != .completed {
            throw AudioExporterError.encodingFailed(exportSession.error?.localizedDescription ?? "未知编码错误")
        }
    }
}
