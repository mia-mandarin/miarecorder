import Foundation

public enum ProjectMode: String, Codable, Sendable {
    case scripted
    case freeform
}

public enum ExportFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case wav
    case m4a

    public var id: String { rawValue }

    public var fileExtension: String { rawValue }

    public var displayName: String {
        switch self {
        case .wav: return "WAV (无损 48kHz)"
        case .m4a: return "M4A (AAC 256kbps)"
        }
    }
}

public struct TextSpan: Codable, Equatable, Hashable, Sendable {
    public var lowerBound: Int
    public var upperBound: Int

    public init(lowerBound: Int, upperBound: Int) {
        self.lowerBound = lowerBound
        self.upperBound = upperBound
    }
}

public struct WordToken: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var text: String
    public var startTime: Double
    public var endTime: Double
    public var confidence: Double
    public var isMuted: Bool
    public var followedBySentenceBreak: Bool
    public var matchedRefIndex: Int?

    public init(
        id: UUID = UUID(),
        text: String,
        startTime: Double,
        endTime: Double,
        confidence: Double = 1.0,
        isMuted: Bool = false,
        followedBySentenceBreak: Bool = false,
        matchedRefIndex: Int? = nil
    ) {
        self.id = id
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.confidence = confidence
        self.isMuted = isMuted
        self.followedBySentenceBreak = followedBySentenceBreak
        self.matchedRefIndex = matchedRefIndex
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, startTime, endTime, confidence, isMuted, followedBySentenceBreak, matchedRefIndex
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.text = try c.decode(String.self, forKey: .text)
        self.startTime = try c.decode(Double.self, forKey: .startTime)
        self.endTime = try c.decode(Double.self, forKey: .endTime)
        self.confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 1.0
        self.isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        self.followedBySentenceBreak = try c.decodeIfPresent(Bool.self, forKey: .followedBySentenceBreak) ?? false
        self.matchedRefIndex = try c.decodeIfPresent(Int.self, forKey: .matchedRefIndex)
    }
}

public struct TakeQualityDetails: Codable, Equatable, Sendable {
    public var snrDB: Double
    public var clippingRatio: Double
    public var alignmentConfidence: Double
    public var pacingScore: Double

    public init(
        snrDB: Double,
        clippingRatio: Double,
        alignmentConfidence: Double,
        pacingScore: Double
    ) {
        self.snrDB = snrDB
        self.clippingRatio = clippingRatio
        self.alignmentConfidence = alignmentConfidence
        self.pacingScore = pacingScore
    }

    public var hasClipping: Bool { clippingRatio > 0.001 }
}

public struct AudioSpan: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var startTime: Double
    public var endTime: Double
    public var pauseAfterMs: Int

    public init(id: UUID = UUID(), startTime: Double, endTime: Double, pauseAfterMs: Int = 0) {
        self.id = id
        self.startTime = startTime
        self.endTime = max(startTime, endTime)
        self.pauseAfterMs = max(0, pauseAfterMs)
    }

    private enum CodingKeys: String, CodingKey {
        case id, startTime, endTime, pauseAfterMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.startTime = try c.decode(Double.self, forKey: .startTime)
        let rawEnd = try c.decode(Double.self, forKey: .endTime)
        self.endTime = max(self.startTime, rawEnd)
        self.pauseAfterMs = max(0, try c.decodeIfPresent(Int.self, forKey: .pauseAfterMs) ?? 0)
    }

    public var duration: Double {
        max(0, endTime - startTime)
    }
}

public struct EditWarning: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case missingWords
        case tightEdge
        case internalEdit
        case audioQuality
    }

    public enum Severity: String, Codable, Sendable {
        case high
        case medium
    }

    public var id: UUID
    public var kind: Kind
    public var severity: Severity
    public var message: String
    public var timestamp: Double?

    public init(
        id: UUID = UUID(),
        kind: Kind,
        severity: Severity,
        message: String,
        timestamp: Double? = nil
    ) {
        self.id = id
        self.kind = kind
        self.severity = severity
        self.message = message
        self.timestamp = timestamp
    }
}

public struct Take: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var sessionId: UUID
    public var startTime: Double
    public var endTime: Double
    public var trimStart: Double
    public var trimEnd: Double
    public var hardMaxEnd: Double?
    public var spans: [AudioSpan]
    public var aiOriginalSpans: [AudioSpan]?
    public var isManuallyEdited: Bool
    public var transcript: String
    public var words: [WordToken]
    /// The user chose this take for its line; AI never replaces it. At most one per line.
    public var isStarred: Bool
    /// Recorded with this line on screen, so `startTime...endTime` belongs to the line alone.
    public var isLineRecorded: Bool
    public var qualityScore: Double?
    public var qualityDetails: TakeQualityDetails?
    public var isAIRecommended: Bool
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        sessionId: UUID,
        startTime: Double,
        endTime: Double,
        trimStart: Double? = nil,
        trimEnd: Double? = nil,
        hardMaxEnd: Double? = nil,
        spans: [AudioSpan] = [],
        aiOriginalSpans: [AudioSpan]? = nil,
        isManuallyEdited: Bool = false,
        transcript: String = "",
        words: [WordToken] = [],
        isStarred: Bool = false,
        qualityScore: Double? = nil,
        qualityDetails: TakeQualityDetails? = nil,
        isAIRecommended: Bool = false,
        isLineRecorded: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.sessionId = sessionId
        self.startTime = startTime
        self.endTime = endTime
        self.trimStart = trimStart ?? startTime
        self.trimEnd = trimEnd ?? endTime
        self.hardMaxEnd = hardMaxEnd
        self.spans = spans
        self.aiOriginalSpans = aiOriginalSpans
        self.isManuallyEdited = isManuallyEdited
        self.transcript = transcript
        self.words = words
        self.isStarred = isStarred
        self.qualityScore = qualityScore
        self.qualityDetails = qualityDetails
        self.isAIRecommended = isAIRecommended
        self.isLineRecorded = isLineRecorded
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, sessionId, startTime, endTime, trimStart, trimEnd, hardMaxEnd, spans
        case aiOriginalSpans, isManuallyEdited
        case transcript, words, isStarred, qualityScore, qualityDetails
        case isAIRecommended, isLineRecorded, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.sessionId = try c.decode(UUID.self, forKey: .sessionId)
        self.startTime = try c.decode(Double.self, forKey: .startTime)
        self.endTime = try c.decode(Double.self, forKey: .endTime)
        self.trimStart = try c.decodeIfPresent(Double.self, forKey: .trimStart) ?? self.startTime
        self.trimEnd = try c.decodeIfPresent(Double.self, forKey: .trimEnd) ?? self.endTime
        self.hardMaxEnd = try c.decodeIfPresent(Double.self, forKey: .hardMaxEnd)
        self.spans = try c.decodeIfPresent([AudioSpan].self, forKey: .spans) ?? []
        self.aiOriginalSpans = try c.decodeIfPresent([AudioSpan].self, forKey: .aiOriginalSpans)
        self.isManuallyEdited = try c.decodeIfPresent(Bool.self, forKey: .isManuallyEdited) ?? false
        self.transcript = try c.decodeIfPresent(String.self, forKey: .transcript) ?? ""
        self.words = try c.decodeIfPresent([WordToken].self, forKey: .words) ?? []
        self.isStarred = try c.decodeIfPresent(Bool.self, forKey: .isStarred) ?? false
        self.qualityScore = try c.decodeIfPresent(Double.self, forKey: .qualityScore)
        self.qualityDetails = try c.decodeIfPresent(TakeQualityDetails.self, forKey: .qualityDetails)
        self.isAIRecommended = try c.decodeIfPresent(Bool.self, forKey: .isAIRecommended) ?? false
        self.isLineRecorded = try c.decodeIfPresent(Bool.self, forKey: .isLineRecorded) ?? false
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    public var isMultiSpan: Bool {
        spans.count >= 2
    }

    public var effectiveSpans: [AudioSpan] {
        if !spans.isEmpty {
            return spans.filter { $0.endTime > $0.startTime }
        }
        if trimEnd > trimStart {
            return [AudioSpan(startTime: trimStart, endTime: trimEnd, pauseAfterMs: 0)]
        }
        return []
    }

    public var duration: Double {
        let active = effectiveSpans
        guard !active.isEmpty else { return 0 }
        let speech = active.reduce(0.0) { $0 + $1.duration }
        let pauses = active.dropLast().reduce(0.0) { $0 + Double($1.pauseAfterMs) / 1000.0 }
        return speech + pauses
    }

    public var effectiveTranscript: String {
        if words.isEmpty { return transcript }
        let kept = words.filter { !$0.isMuted }.map(\.text)
        return BilingualText.joinTokensForDisplay(kept)
    }
}

public struct ScriptLine: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var chapterId: UUID
    public var text: String
    public var spokenText: String
    public var noteSpans: [TextSpan]
    public var isNoteOnly: Bool
    public var isAdLib: Bool
    public var isExcluded: Bool
    public var takes: [Take]
    public var selectedTakeId: UUID?
    public var customPauseAfterMs: Int?
    public var warnings: [EditWarning]
    public var warningsDismissed: Bool

    public init(
        id: UUID = UUID(),
        chapterId: UUID,
        text: String,
        spokenText: String? = nil,
        noteSpans: [TextSpan] = [],
        isNoteOnly: Bool = false,
        isAdLib: Bool = false,
        isExcluded: Bool = false,
        takes: [Take] = [],
        selectedTakeId: UUID? = nil,
        customPauseAfterMs: Int? = nil,
        warnings: [EditWarning] = [],
        warningsDismissed: Bool = false
    ) {
        self.id = id
        self.chapterId = chapterId
        self.text = text
        self.spokenText = spokenText ?? text
        self.noteSpans = noteSpans
        self.isNoteOnly = isNoteOnly
        self.isAdLib = isAdLib
        self.isExcluded = isExcluded
        self.takes = takes
        self.selectedTakeId = selectedTakeId
        self.customPauseAfterMs = customPauseAfterMs
        self.warnings = warnings
        self.warningsDismissed = warningsDismissed
    }

    private enum CodingKeys: String, CodingKey {
        case id, chapterId, text, spokenText, noteSpans, isNoteOnly, isAdLib, isExcluded
        case takes, selectedTakeId, customPauseAfterMs, warnings, warningsDismissed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.chapterId = try c.decode(UUID.self, forKey: .chapterId)
        self.text = try c.decode(String.self, forKey: .text)
        self.spokenText = try c.decodeIfPresent(String.self, forKey: .spokenText) ?? self.text
        self.noteSpans = try c.decodeIfPresent([TextSpan].self, forKey: .noteSpans) ?? []
        self.isNoteOnly = try c.decodeIfPresent(Bool.self, forKey: .isNoteOnly) ?? false
        self.isAdLib = try c.decodeIfPresent(Bool.self, forKey: .isAdLib) ?? false
        self.isExcluded = try c.decodeIfPresent(Bool.self, forKey: .isExcluded) ?? false
        self.takes = try c.decodeIfPresent([Take].self, forKey: .takes) ?? []
        self.selectedTakeId = try c.decodeIfPresent(UUID.self, forKey: .selectedTakeId)
        self.customPauseAfterMs = try c.decodeIfPresent(Int.self, forKey: .customPauseAfterMs)
        self.warnings = try c.decodeIfPresent([EditWarning].self, forKey: .warnings) ?? []
        self.warningsDismissed = try c.decodeIfPresent(Bool.self, forKey: .warningsDismissed) ?? false
    }

    public var activeWarnings: [EditWarning] {
        (warningsDismissed || isExcluded || isNoteOnly) ? [] : warnings
    }

    public var selectedTake: Take? {
        if let selectedTakeId, let found = takes.first(where: { $0.id == selectedTakeId }) {
            return found
        }
        return takes.last
    }

    public var subtitleText: String {
        let base = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isAdLib && !base.isEmpty {
            return base
        }
        if let take = selectedTake {
            let eff = take.effectiveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !eff.isEmpty { return eff }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension ScriptLine {
    /// Uses this take and locks it in, so AI and later recordings don't replace it.
    public mutating func chooseTake(_ takeId: UUID) {
        guard takes.contains(where: { $0.id == takeId }) else { return }
        for ti in takes.indices { takes[ti].isStarred = takes[ti].id == takeId }
        selectedTakeId = takeId
    }

    /// Uses this take without locking it in, releasing any earlier choice of another take.
    public mutating func selectTake(_ takeId: UUID) {
        guard takes.contains(where: { $0.id == takeId }) else { return }
        for ti in takes.indices where takes[ti].id != takeId { takes[ti].isStarred = false }
        selectedTakeId = takeId
    }
}

public struct Chapter: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var explicitFilename: String?
    public var lines: [ScriptLine]

    public init(
        id: UUID = UUID(),
        title: String,
        explicitFilename: String? = nil,
        lines: [ScriptLine] = []
    ) {
        self.id = id
        self.title = title
        self.explicitFilename = explicitFilename
        self.lines = lines
    }

    public func suggestedExportFilename(index: Int, format: ExportFormat) -> String {
        if let explicit = explicitFilename?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            let sanitized = Self.sanitizeFilename(explicit)
            let url = URL(fileURLWithPath: sanitized)
            let stem = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension.lowercased()
            if ext == format.fileExtension {
                return sanitized
            }
            return "\(stem).\(format.fileExtension)"
        }
        let prefix = String(format: "%02d", index + 1)
        let safeTitle = Self.sanitizeFilename(title)
        return "\(prefix)_\(safeTitle).\(format.fileExtension)"
    }

    public static func sanitizeFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let parts = name.components(separatedBy: invalid).filter { !$0.isEmpty }
        let joined = parts.joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? "chapter" : joined
    }

    public var activeWarningCount: Int {
        lines.reduce(0) { $0 + $1.activeWarnings.count }
    }

    public func exportDuration(polish: PolishSettings) -> Double {
        let pauseSec = Double(polish.interSentencePauseMs) / 1000.0
        let active = lines.filter { !$0.isExcluded && !$0.isNoteOnly && $0.selectedTake != nil }
        guard !active.isEmpty else { return 0 }
        let speech = active.reduce(0.0) { $0 + ($1.selectedTake?.duration ?? 0) }
        let pauses = active.dropLast().reduce(0.0) { acc, line in
            acc + (line.customPauseAfterMs.map { Double($0) / 1000.0 } ?? pauseSec)
        }
        return speech + pauses
    }
}

public struct RecordingSession: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var audioFilename: String
    public var sampleRate: Double
    public var duration: Double
    public var createdAt: Date
    /// Original name of an imported file; nil for recordings made in the app.
    public var sourceFilename: String?

    public init(
        id: UUID = UUID(),
        audioFilename: String,
        sampleRate: Double = 48000,
        duration: Double = 0,
        createdAt: Date = Date(),
        sourceFilename: String? = nil
    ) {
        self.id = id
        self.audioFilename = audioFilename
        self.sampleRate = sampleRate
        self.duration = duration
        self.createdAt = createdAt
        self.sourceFilename = sourceFilename
    }
}

public enum EventKind: Codable, Equatable, Sendable {
    case lineFocus(UUID)
    case retake(UUID)
    case starLast(UUID)
    case pause
    case resume
    case lookupMuteStart(String)
    case lookupMuteEnd
}

public struct RecordingEvent: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var sessionId: UUID
    public var timestamp: Double
    public var kind: EventKind

    public init(
        id: UUID = UUID(),
        sessionId: UUID,
        timestamp: Double,
        kind: EventKind
    ) {
        self.id = id
        self.sessionId = sessionId
        self.timestamp = timestamp
        self.kind = kind
    }
}

public struct PolishSettings: Codable, Equatable, Sendable {
    public var enableDenoise: Bool
    public var enableLoudnessNorm: Bool
    public var targetLUFS: Double
    public var interSentencePauseMs: Int
    public var crossfadeMs: Int
    public var trimSilence: Bool

    public init(
        enableDenoise: Bool = true,
        enableLoudnessNorm: Bool = true,
        targetLUFS: Double = -14.0,
        interSentencePauseMs: Int = 50,
        crossfadeMs: Int = 20,
        trimSilence: Bool = true
    ) {
        self.enableDenoise = enableDenoise
        self.enableLoudnessNorm = enableLoudnessNorm
        self.targetLUFS = targetLUFS
        self.interSentencePauseMs = interSentencePauseMs
        self.crossfadeMs = crossfadeMs
        self.trimSilence = trimSilence
    }

    private enum CodingKeys: String, CodingKey {
        case enableDenoise, enableLoudnessNorm, targetLUFS, interSentencePauseMs, crossfadeMs, trimSilence
        case sentencePauseMs // written only by the short-lived version whose default was 0
        case linePauseMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = PolishSettings()
        enableDenoise = try c.decodeIfPresent(Bool.self, forKey: .enableDenoise) ?? defaults.enableDenoise
        enableLoudnessNorm = try c.decodeIfPresent(Bool.self, forKey: .enableLoudnessNorm) ?? defaults.enableLoudnessNorm
        targetLUFS = try c.decodeIfPresent(Double.self, forKey: .targetLUFS) ?? defaults.targetLUFS
        crossfadeMs = try c.decodeIfPresent(Int.self, forKey: .crossfadeMs) ?? defaults.crossfadeMs
        trimSilence = try c.decodeIfPresent(Bool.self, forKey: .trimSilence) ?? defaults.trimSilence
        if let pause = try c.decodeIfPresent(Int.self, forKey: .linePauseMs) {
            interSentencePauseMs = pause
        } else if let pause = try c.decodeIfPresent(Int.self, forKey: .sentencePauseMs) {
            interSentencePauseMs = pause == 0 ? defaults.interSentencePauseMs : pause
        } else {
            // An untouched old default (350) moves to the new one.
            let legacy = try c.decodeIfPresent(Int.self, forKey: .interSentencePauseMs) ?? 350
            interSentencePauseMs = legacy == 350 ? defaults.interSentencePauseMs : legacy
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enableDenoise, forKey: .enableDenoise)
        try c.encode(enableLoudnessNorm, forKey: .enableLoudnessNorm)
        try c.encode(targetLUFS, forKey: .targetLUFS)
        try c.encode(interSentencePauseMs, forKey: .linePauseMs)
        try c.encode(interSentencePauseMs, forKey: .interSentencePauseMs) // still required by older app versions
        try c.encode(crossfadeMs, forKey: .crossfadeMs)
        try c.encode(trimSilence, forKey: .trimSilence)
    }
}

public struct Project: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var mode: ProjectMode
    public var rawScript: String
    public var treatBracketsAsNotes: Bool
    /// Each line of the script is one sentence to record, however long, and nothing inside its takes is cut out.
    public var keepsLinesWhole: Bool
    public var chapters: [Chapter]
    public var sessions: [RecordingSession]
    public var events: [RecordingEvent]
    public var polishSettings: PolishSettings

    public init(
        id: UUID = UUID(),
        title: String = "未命名项目",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        mode: ProjectMode = .scripted,
        rawScript: String = "",
        treatBracketsAsNotes: Bool = true,
        keepsLinesWhole: Bool = false,
        chapters: [Chapter] = [],
        sessions: [RecordingSession] = [],
        events: [RecordingEvent] = [],
        polishSettings: PolishSettings = PolishSettings()
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.mode = mode
        self.rawScript = rawScript
        self.treatBracketsAsNotes = treatBracketsAsNotes
        self.keepsLinesWhole = keepsLinesWhole
        self.chapters = chapters
        self.sessions = sessions
        self.events = events
        self.polishSettings = polishSettings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        mode = try c.decode(ProjectMode.self, forKey: .mode)
        rawScript = try c.decode(String.self, forKey: .rawScript)
        treatBracketsAsNotes = try c.decode(Bool.self, forKey: .treatBracketsAsNotes)
        keepsLinesWhole = try c.decodeIfPresent(Bool.self, forKey: .keepsLinesWhole) ?? false // added later
        chapters = try c.decode([Chapter].self, forKey: .chapters)
        sessions = try c.decode([RecordingSession].self, forKey: .sessions)
        events = try c.decode([RecordingEvent].self, forKey: .events)
        polishSettings = try c.decode(PolishSettings.self, forKey: .polishSettings)
    }

    public var allLines: [ScriptLine] {
        chapters.flatMap(\.lines)
    }

    public var spokenLines: [ScriptLine] {
        allLines.filter { !$0.isNoteOnly }
    }

    /// Lines to read out, in script order.
    public var promptLines: [ScriptLine] {
        allLines.filter { !$0.isNoteOnly && !$0.isAdLib }
    }

    /// Takes in the order they were spoken. Times only compare within one recording, so the recording comes first.
    func inRecordingOrder(_ takes: [Take]) -> [Take] {
        let order = Dictionary(sessions.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        return takes.enumerated().sorted {
            (order[$0.element.sessionId] ?? 0, $0.element.startTime, $0.offset)
                < (order[$1.element.sessionId] ?? 0, $1.element.startTime, $1.offset)
        }.map(\.element)
    }

    public mutating func updateLine(_ lineId: UUID, _ change: (inout ScriptLine) -> Void) {
        for ci in chapters.indices {
            if let li = chapters[ci].lines.firstIndex(where: { $0.id == lineId }) {
                change(&chapters[ci].lines[li])
                return
            }
        }
    }

    /// True when any line has a take, i.e. rebuilding the chapters from the script would lose cutting work.
    public var hasCuts: Bool {
        allLines.contains { !$0.takes.isEmpty }
    }

    /// True when there is source audio but no AI-produced cut yet (every take, if any, was made by hand).
    public var isManualCutOnly: Bool {
        !sessions.isEmpty && !allLines.contains { line in
            line.takes.contains { !$0.isManuallyEdited }
        }
    }

    public var totalRecordedDuration: Double {
        sessions.reduce(0) { $0 + $1.duration }
    }

    public var selectedExportDuration: Double {
        let pauseSec = Double(polishSettings.interSentencePauseMs) / 1000.0
        let active = allLines.filter { !$0.isExcluded && !$0.isNoteOnly && $0.selectedTake != nil }
        guard !active.isEmpty else { return 0 }
        let speech = active.reduce(0.0) { $0 + ($1.selectedTake?.duration ?? 0) }
        let pauses = active.dropLast().reduce(0.0) { acc, line in
            acc + (line.customPauseAfterMs.map { Double($0) / 1000.0 } ?? pauseSec)
        }
        return speech + pauses
    }

    public var hasMeaningfulChapters: Bool {
        if chapters.count > 1 { return true }
        if let first = chapters.first {
            return first.explicitFilename != nil || first.title != "默认章节"
        }
        return false
    }
}
