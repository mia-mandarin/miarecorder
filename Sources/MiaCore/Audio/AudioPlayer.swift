import AVFoundation
import Foundation

public enum PlaybackMode: String, Equatable, Sendable {
    case edited
    case raw
}

public final class AudioPlayer: ObservableObject {
    @Published public private(set) var isPlaying = false
    @Published public private(set) var currentPlayingID: String?
    @Published public private(set) var currentTime: Double = 0
    @Published public private(set) var duration: Double = 0
    @Published public private(set) var playbackMode: PlaybackMode = .edited
    @Published public private(set) var activeSessionId: UUID?
    @Published public private(set) var rawPlayheadTime: Double = 0
    @Published public private(set) var activeClipSpanId: UUID?
    @Published public private(set) var activeParagraphId: String?

    struct MapEntry {
        let outStart: Double
        let outEnd: Double
        let rawStart: Double
        let rawEnd: Double
        let spanId: UUID?
        var sessionId: UUID? = nil
    }

    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var isEngineConfigured = false
    private var progressTimer: Timer?
    private var playbackStartDate: Date?
    private var currentSampleRate: Double = 48000
    private var timelineMap: [MapEntry] = []

    public init() {}

    deinit {
        stop()
    }

    public func playSamples(
        _ samples: [Float],
        sampleRate: Double,
        id: String,
        mode: PlaybackMode = .edited,
        sessionId: UUID? = nil,
        paragraphId: String? = nil,
        rawStart: Double = 0
    ) {
        playSamplesInternal(
            samples,
            sampleRate: sampleRate,
            id: id,
            mode: mode,
            sessionId: sessionId,
            paragraphId: paragraphId,
            map: [MapEntry(outStart: 0, outEnd: Double(samples.count) / max(1, sampleRate), rawStart: rawStart, rawEnd: rawStart + Double(samples.count) / max(1, sampleRate), spanId: nil)]
        )
    }

    private func playSamplesInternal(
        _ samples: [Float],
        sampleRate: Double,
        id: String,
        mode: PlaybackMode,
        sessionId: UUID?,
        paragraphId: String?,
        map: [MapEntry]
    ) {
        stop()
        guard !samples.isEmpty, sampleRate > 0 else { return }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else { return }

        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let dst = buffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!, count: samples.count)
            }
        }

        if engine.isRunning {
            engine.stop()
        }
        engine.reset()
        if !isEngineConfigured {
            engine.attach(playerNode)
            isEngineConfigured = true
        }
        engine.disconnectNodeOutput(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)

        do {
            try engine.start()
        } catch {
            return
        }

        let totalDur = Double(samples.count) / sampleRate
        self.currentSampleRate = sampleRate
        self.playbackStartDate = Date()
        self.timelineMap = map

        let firstEntry = map.first
        DispatchQueue.main.async {
            self.currentPlayingID = id
            self.playbackMode = mode
            self.activeSessionId = sessionId
            self.activeParagraphId = paragraphId
            self.duration = totalDur
            self.currentTime = 0
            self.rawPlayheadTime = firstEntry?.rawStart ?? 0
            self.activeClipSpanId = firstEntry?.spanId
            self.isPlaying = true
        }

        playerNode.scheduleBuffer(buffer, at: nil, options: []) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.currentPlayingID == id else { return }
                self.stop()
            }
        }
        playerNode.play()

        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
            guard let self, let start = self.playbackStartDate else { return }
            let elapsed = min(self.duration, Date().timeIntervalSince(start))
            let mapped = self.mapOutputTime(elapsed)
            DispatchQueue.main.async {
                self.currentTime = elapsed
                self.rawPlayheadTime = mapped.rawTime
                self.activeClipSpanId = mapped.spanId
                if let sid = mapped.sessionId, sid != self.activeSessionId { self.activeSessionId = sid }
            }
        }
    }

    private func mapOutputTime(_ t: Double) -> (rawTime: Double, spanId: UUID?, sessionId: UUID?) {
        for entry in timelineMap {
            if t >= entry.outStart && t <= entry.outEnd {
                let dur = max(1e-6, entry.outEnd - entry.outStart)
                let frac = max(0, min(1, (t - entry.outStart) / dur))
                return (entry.rawStart + frac * (entry.rawEnd - entry.rawStart), entry.spanId, entry.sessionId)
            }
        }
        if let last = timelineMap.last {
            return (last.rawEnd, last.spanId, last.sessionId)
        }
        return (0, nil, nil)
    }

    /// Plays continuous raw audio from `[startTime, endTime]` including dimmed/excluded regions.
    public func playRawSlice(
        sessionId: UUID,
        url: URL,
        startTime: Double,
        endTime: Double,
        paragraphId: String? = nil,
        id: String? = nil
    ) {
        guard endTime > startTime + 0.02,
              let data = try? AudioDSP.readSlice(from: url, startTime: startTime, endTime: endTime),
              !data.samples.isEmpty else { return }
        var samples = data.samples
        AudioDSP.applyAsymmetricEdgeFades(&samples, fadeInSamples: Int(data.sampleRate * 0.008), fadeOutSamples: Int(data.sampleRate * 0.012))
        let dur = Double(samples.count) / data.sampleRate
        playSamplesInternal(
            samples,
            sampleRate: data.sampleRate,
            id: id ?? "raw-\(paragraphId ?? sessionId.uuidString)",
            mode: .raw,
            sessionId: sessionId,
            paragraphId: paragraphId,
            map: [MapEntry(outStart: 0, outEnd: dur, rawStart: startTime, rawEnd: startTime + dur, spanId: nil)]
        )
    }

    /// Plays highlighted WYSIWYG clips seamlessly starting from `fromRawTime`, skipping dimmed gaps
    /// while driving a live playhead synchronized to raw audio timestamps. Joins clips exactly like export does:
    /// back to back, plus silence only where a pause is set, during which the playhead waits at the clip's end.
    /// - Parameter keepsOrder: play all clips in the given (script) order instead of by time from `fromRawTime`.
    public func playEditedClips(
        clips: [EditableClipRef],
        fromRawTime: Double,
        defaultPauseMs: Int,
        keepsOrder: Bool = false,
        sessionURLProvider: (UUID) -> URL?,
        paragraphId: String? = nil,
        id: String? = nil
    ) {
        guard let edited = Self.assembleEditedClips(
            clips: clips,
            fromRawTime: fromRawTime,
            defaultPauseMs: defaultPauseMs,
            keepsOrder: keepsOrder,
            sessionURLProvider: sessionURLProvider
        ) else { return }
        playSamplesInternal(
            edited.samples,
            sampleRate: edited.sampleRate,
            id: id ?? "edited-\(paragraphId ?? "active")",
            mode: .edited,
            sessionId: edited.sessionId,
            paragraphId: paragraphId,
            map: edited.map
        )
    }

    static func assembleEditedClips(
        clips: [EditableClipRef],
        fromRawTime: Double,
        defaultPauseMs: Int,
        keepsOrder: Bool = false,
        sessionURLProvider: (UUID) -> URL?
    ) -> (samples: [Float], sampleRate: Double, map: [MapEntry], sessionId: UUID?)? {
        let sorted = keepsOrder ? clips : clips.sorted { $0.startTime < $1.startTime }
        guard !sorted.isEmpty else { return nil }

        // Collect clips starting from fromRawTime (if inside a clip, trim its start; if in a gap, take subsequent clips)
        var queue: [(clip: EditableClipRef, playStart: Double)] = []
        for clip in sorted {
            if keepsOrder {
                queue.append((clip, clip.startTime))
                continue
            }
            if clip.endTime <= fromRawTime + 0.03 { continue }
            let start = (fromRawTime > clip.startTime && fromRawTime < clip.endTime - 0.04) ? fromRawTime : clip.startTime
            queue.append((clip, start))
        }
        if queue.isEmpty {
            // If playhead was at/after the last clip, restart from the beginning of the paragraph
            queue = sorted.map { ($0, $0.startTime) }
        }

        var combined: [Float] = []
        var map: [MapEntry] = []
        var sr = 48000.0

        for (i, item) in queue.enumerated() {
            let clip = item.clip
            guard let url = sessionURLProvider(clip.sessionId),
                  let data = try? AudioDSP.readSlice(from: url, startTime: item.playStart, endTime: clip.endTime),
                  !data.samples.isEmpty else { continue }
            sr = data.sampleRate

            var slice = data.samples
            AudioDSP.fadeClipEdges(&slice, sampleRate: sr)

            let outStart = Double(combined.count) / sr
            combined.append(contentsOf: slice)
            let outEnd = Double(combined.count) / sr
            map.append(MapEntry(
                outStart: outStart,
                outEnd: outEnd,
                rawStart: item.playStart,
                rawEnd: clip.endTime,
                spanId: clip.spanId,
                sessionId: clip.sessionId
            ))

            let pause = AudioDSP.silence(ms: clip.pauseAfterMs >= 0 ? clip.pauseAfterMs : defaultPauseMs, sampleRate: sr)
            if i < queue.count - 1 && !pause.isEmpty {
                combined.append(contentsOf: pause)
                map.append(MapEntry(
                    outStart: outEnd,
                    outEnd: Double(combined.count) / sr,
                    rawStart: clip.endTime,
                    rawEnd: clip.endTime,
                    spanId: nil,
                    sessionId: clip.sessionId
                ))
            }
        }

        guard !combined.isEmpty else { return nil }
        return (combined, sr, map, queue.first?.clip.sessionId)
    }

    /// Plays a short 0.85s audition focused on the left or right edge of a clip after dragging.
    public func playEdgeAudition(sessionId: UUID, url: URL, clipStart: Double, clipEnd: Double, isLeftEdge: Bool) {
        let len = min(0.85, max(0.10, clipEnd - clipStart))
        let s = isLeftEdge ? clipStart : max(clipStart, clipEnd - len)
        let e = isLeftEdge ? min(clipEnd, clipStart + len) : clipEnd
        playRawSlice(sessionId: sessionId, url: url, startTime: s, endTime: e, id: "edge-\(isLeftEdge ? "L" : "R")")
    }

    /// Plays raw audio surrounding a clip (`±contextPad`) so the user can check consonants/breaths in context.
    public func playClipWithContext(sessionId: UUID, url: URL, clipStart: Double, clipEnd: Double, contextPad: Double = 0.60, paragraphId: String? = nil) {
        let s = max(0, clipStart - contextPad)
        let e = clipEnd + contextPad
        playRawSlice(sessionId: sessionId, url: url, startTime: s, endTime: e, paragraphId: paragraphId, id: "ctx-\(paragraphId ?? sessionId.uuidString)")
    }

    public func playTake(_ take: Take, from sessionURL: URL, crossfadeMs: Int = 15) {
        playTake(take, crossfadeMs: crossfadeMs) { try AudioDSP.readSlice(from: sessionURL, startTime: $0, endTime: $1) }
    }

    public func playTake(_ take: Take, crossfadeMs: Int = 15, readSlice: (Double, Double) throws -> AudioBufferData) {
        guard let audio = Self.assembleTake(take, crossfadeMs: crossfadeMs, readSlice: readSlice) else { return }
        playSamples(audio.samples, sampleRate: audio.sampleRate, id: "take-\(take.id.uuidString)")
    }

    /// Reads only the part of the session the take uses, with every time in the take shifted to match.
    static func assembleTake(
        _ take: Take,
        crossfadeMs: Int,
        readSlice: (Double, Double) throws -> AudioBufferData
    ) -> AudioBufferData? {
        let spans = take.effectiveSpans
        guard let start = spans.map(\.startTime).min(),
              let end = spans.map(\.endTime).max(),
              let data = try? readSlice(start, end),
              !data.samples.isEmpty else { return nil }
        var relative = take
        relative.trimStart = 0
        relative.trimEnd = end - start
        relative.spans = take.spans.map { span in
            var s = span
            s.startTime = max(0, span.startTime - start)
            s.endTime = max(0, span.endTime - start)
            return s
        }
        relative.words = take.words.map { word in
            var w = word
            w.startTime = max(0, word.startTime - start)
            w.endTime = max(0, word.endTime - start)
            return w
        }
        let samples = AudioDSP.extractCleanTakeSamples(
            take: relative,
            sessionSamples: data.samples,
            sampleRate: data.sampleRate,
            crossfadeMs: crossfadeMs
        )
        return samples.isEmpty ? nil : AudioBufferData(samples: samples, sampleRate: data.sampleRate)
    }

    public func playProjectPreview(project: Project, sessionURLProvider: (RecordingSession) -> URL) {
        let rendered = AudioExporter.renderLinesAudio(
            lines: project.allLines,
            sessions: project.sessions,
            polish: project.polishSettings,
            sessionURLProvider: sessionURLProvider
        )
        guard !rendered.audio.isEmpty else { return }
        playSamples(rendered.audio, sampleRate: rendered.sampleRate, id: "project-\(project.id.uuidString)")
    }

    public func stop() {
        progressTimer?.invalidate()
        progressTimer = nil
        playbackStartDate = nil
        if engine.isRunning {
            playerNode.stop()
        }
        DispatchQueue.main.async {
            self.isPlaying = false
            self.currentPlayingID = nil
            self.currentTime = 0
        }
    }
}
