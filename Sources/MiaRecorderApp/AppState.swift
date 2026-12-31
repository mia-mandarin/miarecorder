import AppKit
import Foundation
import MiaCore
import SwiftUI

enum WorkspaceMode: String, CaseIterable, Identifiable {
    case script
    case record
    case edit

    var id: String { rawValue }

    var label: String {
        switch self {
        case .script: return "脚本"
        case .record: return "录音"
        case .edit: return "剪辑"
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var projects: [Project] = []
    @Published var activeProjectId: UUID? {
        // Undo snapshots hold one project's chapters; applying them to another project would overwrite it.
        didSet { if activeProjectId != oldValue { clearUndoHistory() } }
    }
    @Published var activeMode: WorkspaceMode = .script {
        // Off the recording page nothing shows that the microphone is on, and it would pick up editor playback.
        didSet {
            guard oldValue == .record, activeMode != .record else { return }
            demo.stop()
            stopRecordingSession()
        }
    }
    @Published var selectedChapterId: UUID?
    @Published var focusedLineId: UUID?
    @Published var showExportSheet = false
    @Published var showImportSheet = false

    // Teleprompter state
    @Published var teleprompterFontSize: Double = AppSettings.shared.teleprompterFontSize {
        didSet { AppSettings.shared.teleprompterFontSize = teleprompterFontSize }
    }
    @Published var currentSessionId: UUID?
    /// The line being read right now, from when it came on screen.
    struct LinePass: Equatable {
        var lineId: UUID
        var startTime: Double
        var isChosen = false
    }
    @Published var currentPass: LinePass?
    private var sessionPasses: [LineSegment] = []
    private var linesBeforeSession: [ScriptLine] = []
    @Published var punchInLineId: UUID?
    @Published var toastMessage: String?

    // AI progress state
    @Published var isProcessingAI = false {
        didSet { if isProcessingAI { demo.unload() } }
    }
    @Published var aiStatusText = ""
    @Published var aiProgress: Double = 0
    @Published var errorMessage: String?

    // Two-layer waveform editor state
    @Published var editorPlayheadTime: Double = 0
    @Published var editorPlayheadSessionId: UUID?
    @Published var selectedClipSpanId: UUID?
    @Published var selectedParagraphId: String?
    @Published var autoAuditionOnEdgeDrag: Bool = true
    @Published var showWarningsOnly: Bool = false
    @Published var useLegacySentenceView: Bool = false
    /// Editor shows every second of the source recordings (manual cutting) instead of only the areas around existing clips.
    @Published var showFullRaw: Bool = false
    @Published var peakCaches: [UUID: SessionPeakCache] = [:]
    @Published var envelopes: [UUID: AcousticEnvelope] = [:]
    @Published var canUndo = false
    @Published var canRedo = false

    private var undoStack: [[Chapter]] = []
    private var redoStack: [[Chapter]] = []
    private var loadingWaveformSessions: Set<UUID> = []

    /// The voice heard last, which the shortcut uses again.
    @Published private(set) var narratorVoice = AppSettings.shared.narratorVoice {
        didSet { AppSettings.shared.narratorVoice = narratorVoice }
    }

    let store = ProjectStore()
    let recorder = AudioRecorder()
    let player = AudioPlayer()
    let pronunciation = PronunciationService()
    let demo = SentenceDemo()

    private let vadService = SileroVADService()
    private let asrService = WhisperASRService()
    private let senseVoiceService = SenseVoiceASRService()
    private var aiTask: Task<Void, Never>?
    private var toastWorkItem: DispatchWorkItem?

    init() {
        recorder.enableMonitoring = AppSettings.shared.enableHeadphoneMonitoring
        recorder.selectedDeviceUID = AppSettings.shared.preferredInputDeviceUID
        recorder.onPauseStateChanged = { [weak self] isPaused, ts in
            Task { @MainActor in
                guard let self, let sid = self.currentSessionId else { return }
                self.appendEvent(sessionId: sid, timestamp: ts, kind: isPaused ? .pause : .resume)
            }
        }
        // The WAV file only becomes readable once it is closed
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopRecordingSession() }
        }
        loadProjects()
    }

    var activeProjectIndex: Int? {
        guard let activeProjectId else { return nil }
        return projects.firstIndex(where: { $0.id == activeProjectId })
    }

    var activeProject: Project? {
        guard let idx = activeProjectIndex else { return nil }
        return projects[idx]
    }

    func loadProjects() {
        projects = store.loadAll()
        if activeProjectId == nil, let first = projects.first {
            activeProjectId = first.id
            selectedChapterId = first.chapters.first?.id
            focusedLineId = first.spokenLines.first?.id
            activeMode = first.sessions.isEmpty ? .script : .edit
            showFullRaw = first.isManualCutOnly
            for session in first.sessions {
                ensureSessionWaveformLoaded(session.id)
            }
        }
    }

    func createScriptProject() {
        let sampleScript = """
        01_intro.wav
        大家好！Welcome back to Mia's Chinese corner.
        今天我们学习三个超级实用的日常表达。[微笑挥手，放慢语速]

        02_vocab.wav
        第一个词：不好意思 (bù hǎo yì si) — excuse me / I'm embarrassed.
        第二个词：没关系 (méi guān xi) — no problem / it doesn't matter.
        第三个词：辛苦了 (xīn kǔ le) — thank you for your hard work!
        """
        let treat = AppSettings.shared.treatBracketsAsNotes
        let keepsLines = AppSettings.shared.keepsLinesWhole
        let chapters = ScriptParser.parse(rawText: sampleScript, treatBracketsAsNotes: treat, keepsLinesWhole: keepsLines)
        let project = Project(
            title: "新教学视频",
            mode: .scripted,
            rawScript: sampleScript,
            treatBracketsAsNotes: treat,
            keepsLinesWhole: keepsLines,
            chapters: chapters
        )
        projects.insert(project, at: 0)
        activeProjectId = project.id
        selectedChapterId = project.chapters.first?.id
        focusedLineId = project.spokenLines.first?.id
        activeMode = .script
        saveActiveProject()
    }

    func createFreeformProject() {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        let title = "自由录音 \(formatter.string(from: Date()))"
        let chapter = Chapter(title: "自由录音", lines: [])
        let project = Project(
            title: title,
            mode: .freeform,
            rawScript: "",
            treatBracketsAsNotes: false,
            chapters: [chapter]
        )
        projects.insert(project, at: 0)
        activeProjectId = project.id
        selectedChapterId = chapter.id
        focusedLineId = nil
        activeMode = .record
        saveActiveProject()
    }

    func selectProject(_ project: Project) {
        stopRecordingSession()
        player.stop()
        activeProjectId = project.id
        selectedChapterId = project.chapters.first?.id
        focusedLineId = project.spokenLines.first?.id
        activeMode = project.sessions.isEmpty ? (project.mode == .freeform ? .record : .script) : .edit
        showFullRaw = project.isManualCutOnly
        clearUndoHistory()
        peakCaches.removeAll()
        envelopes.removeAll()
        for session in project.sessions {
            ensureSessionWaveformLoaded(session.id)
        }
    }

    func renameProject(_ projectId: UUID, to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = projects.firstIndex(where: { $0.id == projectId }) else { return }
        projects[idx].title = trimmed
        try? store.save(projects[idx])
    }

    func deleteProject(_ projectId: UUID) {
        if activeProjectId == projectId {
            stopRecordingSession()
            player.stop()
        }
        try? store.delete(projectId: projectId)
        projects.removeAll { $0.id == projectId }
        if activeProjectId == projectId {
            if let next = projects.first {
                selectProject(next)
            } else {
                activeProjectId = nil
                selectedChapterId = nil
                focusedLineId = nil
            }
        }
    }

    func updateActiveProject(_ mutate: (inout Project) -> Void) {
        guard let idx = activeProjectIndex else { return }
        mutate(&projects[idx])
        projects[idx].updatedAt = Date()
        try? store.save(projects[idx])
    }

    func saveActiveProject() {
        guard let idx = activeProjectIndex else { return }
        try? store.save(projects[idx])
    }

    func reparseScript(rawText: String, treatBracketsAsNotes: Bool, keepsLinesWhole: Bool) {
        guard let idx = activeProjectIndex else { return }
        var project = projects[idx]
        // Merely opening the script tab must not rebuild chapters: that would discard every matched take.
        if project.rawScript == rawText,
           project.treatBracketsAsNotes == treatBracketsAsNotes,
           project.keepsLinesWhole == keepsLinesWhole,
           !project.chapters.isEmpty {
            return
        }
        project.rawScript = rawText
        project.treatBracketsAsNotes = treatBracketsAsNotes
        AppSettings.shared.treatBracketsAsNotes = treatBracketsAsNotes
        project.keepsLinesWhole = keepsLinesWhole
        AppSettings.shared.keepsLinesWhole = keepsLinesWhole

        let parsed = ScriptParser.parse(rawText: rawText, treatBracketsAsNotes: treatBracketsAsNotes, keepsLinesWhole: keepsLinesWhole)
        let (leadingTitle, cleaned) = ScriptImporter.extractLeadingTitleIfAny(chapters: parsed)
        if let leadingTitle, project.title == "新教学视频" || project.title == "未命名项目" {
            project.title = leadingTitle
        } else if project.title == "新教学视频", let first = cleaned.first, first.title != "默认章节" {
            project.title = first.title
        }
        project.chapters = cleaned
        projects[idx] = project
        clearUndoHistory() // snapshots belong to the previous script
        selectedChapterId = cleaned.first?.id
        focusedLineId = project.spokenLines.first?.id
        try? store.save(project)
    }

    func applyImportedScript(_ imported: ImportedScript, treatBracketsAsNotes: Bool, keepsLinesWhole: Bool) {
        guard let idx = activeProjectIndex else { return }
        var project = projects[idx]
        project.rawScript = imported.rawText
        project.treatBracketsAsNotes = treatBracketsAsNotes
        AppSettings.shared.treatBracketsAsNotes = treatBracketsAsNotes
        project.keepsLinesWhole = keepsLinesWhole
        AppSettings.shared.keepsLinesWhole = keepsLinesWhole
        if let title = imported.suggestedTitle, !title.isEmpty {
            project.title = title
        }
        project.chapters = imported.chapters
        projects[idx] = project
        clearUndoHistory() // snapshots belong to the previous script
        selectedChapterId = imported.chapters.first?.id
        focusedLineId = project.spokenLines.first?.id
        try? store.save(project)
    }

    /// Creates a project from an (optional) script plus finished recordings, then opens the editor.
    func createProjectFromRecordings(
        title: String,
        scriptText: String,
        treatBracketsAsNotes: Bool,
        keepsLinesWhole: Bool,
        audioURLs: [URL],
        runAICut: Bool
    ) {
        guard !isProcessingAI, !audioURLs.isEmpty else { return }
        stopRecordingSession()

        let parsed = ScriptParser.parse(rawText: scriptText, treatBracketsAsNotes: treatBracketsAsNotes, keepsLinesWhole: keepsLinesWhole)
        let (leadingTitle, chapters) = ScriptImporter.extractLeadingTitleIfAny(chapters: parsed)
        let isScripted = chapters.contains { $0.lines.contains { !$0.isNoteOnly } }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = leadingTitle ?? audioURLs[0].deletingPathExtension().lastPathComponent
        let project = Project(
            title: trimmedTitle.isEmpty ? fallbackTitle : trimmedTitle,
            mode: isScripted ? .scripted : .freeform,
            rawScript: isScripted ? scriptText : "",
            treatBracketsAsNotes: treatBracketsAsNotes,
            keepsLinesWhole: keepsLinesWhole,
            chapters: isScripted ? chapters : [Chapter(title: "自由录音", lines: [])]
        )
        projects.insert(project, at: 0)
        selectProject(project)
        saveActiveProject()
        importAudioFiles(audioURLs, thenRunAICut: runAICut)
    }

    func importAudioFiles(_ urls: [URL], thenRunAICut: Bool = false) {
        guard !isProcessingAI, let pid = activeProject?.id, !urls.isEmpty else { return }
        // "2_x" before "10_x", so sessions follow the order the user numbered their files in.
        let sorted = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        activeMode = .edit
        isProcessingAI = true
        aiProgress = 0.02

        aiTask = Task {
            var importedCount = 0
            var failures: [String] = []
            for (i, url) in sorted.enumerated() {
                if Task.isCancelled { break }
                aiStatusText = "正在导入录音 (\(i + 1)/\(sorted.count))：\(url.lastPathComponent)"
                let sessionId = UUID()
                let target = store.newSessionURL(projectId: pid, sessionId: sessionId)
                do {
                    let duration = try await Task.detached(priority: .userInitiated) {
                        try AudioResampler.importRecording(from: url, to: target.url)
                    }.value
                    // The project may have been deleted while converting; never resurrect its folder.
                    guard let idx = projects.firstIndex(where: { $0.id == pid }) else {
                        try? store.delete(projectId: pid)
                        break
                    }
                    projects[idx].sessions.append(RecordingSession(
                        id: sessionId,
                        audioFilename: target.relativeFilename,
                        sampleRate: 48000,
                        duration: duration,
                        sourceFilename: url.lastPathComponent
                    ))
                    try? store.save(projects[idx])
                    if activeProjectId == pid {
                        showFullRaw = projects[idx].isManualCutOnly
                        ensureSessionWaveformLoaded(sessionId)
                    }
                    importedCount += 1
                } catch {
                    failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
                aiProgress = Double(i + 1) / Double(sorted.count)
            }

            let cancelled = Task.isCancelled
            isProcessingAI = false
            aiProgress = 0
            aiTask = nil
            if !failures.isEmpty {
                errorMessage = "以下录音导入失败：\n" + failures.joined(separator: "\n")
            }
            if cancelled {
                showToast("已取消导入，保留已完成的 \(importedCount) 个录音")
            } else if importedCount > 0 {
                // Don't auto-cut an incomplete set of recordings, or a project the user navigated away from.
                if thenRunAICut && failures.isEmpty && activeProjectId == pid {
                    runSmartAICut()
                } else {
                    showToast("已导入 \(importedCount) 个录音，可人工框选片段或点击「AI 智能粗剪」")
                }
            }
        }
    }

    // MARK: - Recording & Teleprompter Events

    func startRecordingSession(punchInForLineId: UUID? = nil) async {
        // An AI run writes its result over the project when it finishes, which would drop this recording.
        guard !isProcessingAI else {
            showToast("AI 正在处理，完成或取消后再录音")
            return
        }
        guard currentSessionId == nil else { return }
        let granted = await AudioRecorder.requestPermission()
        guard granted else {
            errorMessage = AudioRecorderError.permissionDenied.localizedDescription
            return
        }
        guard let idx = activeProjectIndex, currentSessionId == nil, !isProcessingAI else { return }

        player.stop()
        demo.stop()
        let projectId = projects[idx].id
        let sessionId = UUID()
        let target = store.newSessionURL(projectId: projectId, sessionId: sessionId)

        do {
            try recorder.startRecording(to: target.url)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        beginSession(id: sessionId, audioFilename: target.relativeFilename, punchInForLineId: punchInForLineId)
        showToast(punchInForLineId == nil ? "开始录音" : "正在补录本句…")
    }

    func beginSession(id sessionId: UUID, audioFilename: String, punchInForLineId: UUID?) {
        guard let idx = activeProjectIndex else { return }
        // Undo snapshots hold no takes from this recording; restoring one would drop them.
        clearUndoHistory()
        linesBeforeSession = projects[idx].allLines
        sessionPasses = []
        punchInLineId = punchInForLineId
        projects[idx].sessions.append(
            RecordingSession(id: sessionId, audioFilename: audioFilename, sampleRate: 48000, duration: 0)
        )
        currentSessionId = sessionId

        let lines = projects[idx].promptLines
        let focused = lines.contains { $0.id == focusedLineId } ? focusedLineId : lines.first?.id
        if let lineId = punchInForLineId ?? focused {
            focusedLineId = lineId
            beginPass(lineId, kind: punchInForLineId == nil ? .lineFocus(lineId) : .retake(lineId))
        }
        saveActiveProject()
    }

    func stopRecordingSession() {
        guard let sid = currentSessionId else { return }
        let duration = recorder.stopRecording()
        commitPass(at: duration)
        let punchLine = punchInLineId
        currentSessionId = nil
        punchInLineId = nil

        guard let pIdx = activeProjectIndex,
              let sIdx = projects[pIdx].sessions.firstIndex(where: { $0.id == sid }) else { return }
        projects[pIdx].sessions[sIdx].duration = duration

        let recordedLines = Set(sessionPasses.filter { $0.speechDuration > 0 }.map(\.lineId)).count
        if projects[pIdx].mode == .scripted, punchLine == nil,
           LineRecording.isRunThrough(segments: sessionPasses, lines: projects[pIdx].promptLines) {
            LineRecording.detach(sessionId: sid, from: &projects[pIdx], before: linesBeforeSession)
            showToast("这次是连续朗读，点「AI 智能粗剪」自动分到每一句")
        } else if punchLine != nil, recordedLines == 0 {
            showToast("没有录到声音，保留原来的录音")
        } else if recordedLines > 0 {
            showToast(punchLine == nil ? "已录好 \(recordedLines) 句，可直接试听或导出" : "补录完成，已换成新的这一遍")
        } else {
            showToast("录音已保存")
        }
        sessionPasses = []
        linesBeforeSession = []
        saveActiveProject()
        showFullRaw = projects[pIdx].isManualCutOnly
        ensureSessionWaveformLoaded(sid, force: true)
    }

    func finishRecordingAndEdit() {
        stopRecordingSession()
        activeMode = .edit
    }

    func toggleRecordingPause() {
        guard currentSessionId != nil else { return }
        if recorder.isCapturePaused {
            player.stop() // playback must not be picked up by the microphone
            demo.stop()
            if currentPass == nil, let fid = focusedLineId { beginPass(fid, kind: .retake(fid)) }
        }
        recorder.togglePause()
        showToast(recorder.isCapturePaused ? "已暂停" : "继续录音")
    }

    // MARK: Line passes

    /// A free recording has no sentences to follow, even when an earlier one was already split into lines.
    private var recordsByLine: Bool { activeProject?.mode == .scripted || punchInLineId != nil }

    /// Marks where the reading of a line starts. The pass becomes a take when it ends.
    private func beginPass(_ lineId: UUID, kind: EventKind) {
        guard let sid = currentSessionId, recordsByLine else { return }
        let now = recorder.currentTimestamp
        currentPass = LinePass(lineId: lineId, startTime: now)
        appendEvent(sessionId: sid, timestamp: now, kind: kind)
    }

    /// Turns the audio since the pass began into a take of its line, playable straight away.
    private func commitPass(at endTime: Double? = nil) {
        guard let pass = currentPass, let sid = currentSessionId, let idx = activeProjectIndex else { return }
        currentPass = nil
        let end = endTime ?? recorder.currentTimestamp
        guard end - pass.startTime >= 0.25,
              let url = sessionURL(forSessionId: sid),
              let audio = try? AudioRecorder.readRecorded(from: url, startTime: pass.startTime, endTime: end),
              let line = projects[idx].allLines.first(where: { $0.id == pass.lineId }) else { return }
        let segment = LineSegment(
            lineId: pass.lineId,
            startTime: pass.startTime,
            endTime: end,
            isChosen: pass.isChosen,
            speechDuration: LineRecording.speechDuration(samples: audio.samples, sampleRate: audio.sampleRate)
        )
        sessionPasses.append(segment)
        guard let take = LineRecording.makeTake(
            segment: segment,
            sessionId: sid,
            samples: audio.samples,
            sampleRate: audio.sampleRate,
            transcript: line.spokenText,
            excluded: LineRecording.mutedIntervals(sessionId: sid, events: projects[idx].events)
        ) else { return }
        clearUndoHistory()
        LineRecording.attach([(pass.lineId, take)], to: &projects[idx], replacesChoice: pass.lineId == punchInLineId)
        saveActiveProject()
    }

    func advanceToNextLine() { moveFocus(by: 1) }

    func moveToPreviousLine() { moveFocus(by: -1) }

    private func moveFocus(by offset: Int) {
        guard recordsByLine, let lines = activeProject?.promptLines, !lines.isEmpty else { return }
        let current = lines.firstIndex { $0.id == focusedLineId }
        jumpToLine(lines[max(0, min(lines.count - 1, current.map { $0 + offset } ?? 0))].id)
    }

    func jumpToLine(_ lineId: UUID) {
        guard let line = activeProject?.allLines.first(where: { $0.id == lineId }) else { return }
        if focusedLineId != lineId { demo.stop() }
        if currentSessionId != nil, currentPass?.lineId != lineId {
            commitPass()
            beginPass(lineId, kind: .lineFocus(lineId))
        } else if currentSessionId == nil, focusedLineId != lineId {
            player.stop()
        }
        focusedLineId = line.id
        selectedChapterId = line.chapterId
        prepareDemos()
    }

    /// Starts another pass of a line, starting the recording first if needed.
    func recordAgain(_ lineId: UUID) {
        guard currentSessionId != nil else {
            jumpToLine(lineId)
            Task { await startRecordingSession() }
            return
        }
        jumpToLine(lineId)
        commitPass()
        beginPass(lineId, kind: .retake(lineId))
        if recorder.isCapturePaused { toggleRecordingPause() }
        let recorded = activeProject?.allLines.first { $0.id == lineId }?.takes.count ?? 0
        showToast("重录本句 · 第 \(recorded + 1) 遍")
    }

    func markRetakeCurrentLine() {
        guard recordsByLine, let fid = focusedLineId else { return }
        recordAgain(fid)
    }

    /// Chooses the pass being read, or the take in use when nothing is being read. Pressing again undoes it.
    func toggleChoiceForCurrentLine() {
        guard recordsByLine, let fid = focusedLineId else { return }
        if let pass = currentPass, let sid = currentSessionId, let idx = activeProjectIndex,
           recorder.currentTimestamp - pass.startTime >= 0.3 {
            currentPass?.isChosen.toggle()
            if pass.isChosen {
                projects[idx].events.removeAll {
                    $0.sessionId == sid && $0.kind == .starLast(fid) && $0.timestamp >= pass.startTime
                }
            } else {
                appendEvent(sessionId: sid, timestamp: recorder.currentTimestamp, kind: .starLast(fid))
            }
            showToast(pass.isChosen ? "已取消选用" : "选用这一遍 ★")
        } else if let take = activeProject?.allLines.first(where: { $0.id == fid })?.selectedTake {
            toggleChoice(takeId: take.id, lineId: fid)
        } else {
            showToast("这句还没有录音")
        }
    }

    func toggleChoice(takeId: UUID, lineId: UUID) {
        updateActiveProject { project in
            project.updateLine(lineId) { line in
                guard let ti = line.takes.firstIndex(where: { $0.id == takeId }) else { return }
                if line.takes[ti].isStarred {
                    line.takes[ti].isStarred = false
                } else {
                    if line.selectedTake?.id != takeId { line.warnings = [] }
                    line.chooseTake(takeId)
                }
            }
        }
    }

    /// Plays a take, pausing any recording first so the microphone doesn't pick it up.
    func togglePlayback(of take: Take) {
        demo.stop()
        if player.isPlaying, player.currentPlayingID == "take-\(take.id.uuidString)" {
            player.stop()
            return
        }
        if currentSessionId != nil {
            if !recorder.isCapturePaused { recorder.togglePause() }
            commitPass()
        }
        guard let url = sessionURL(forSessionId: take.sessionId) else { return }
        let crossfadeMs = activeProject?.polishSettings.crossfadeMs ?? 20
        if take.sessionId == currentSessionId {
            player.playTake(take, crossfadeMs: crossfadeMs) {
                try AudioRecorder.readRecorded(from: url, startTime: $0, endTime: $1)
            }
        } else {
            player.playTake(take, from: url, crossfadeMs: crossfadeMs)
        }
    }

    /// Plays the take in use for the focused line; while reading, that is the pass just read.
    func playCurrentLine() {
        guard recordsByLine, let fid = focusedLineId else { return }
        if !player.isPlaying, let pass = currentPass, pass.lineId == fid,
           recorder.currentTimestamp - pass.startTime >= 0.3 {
            if !recorder.isCapturePaused { recorder.togglePause() }
            let before = Set(activeProject?.allLines.first { $0.id == fid }?.takes.map(\.id) ?? [])
            commitPass()
            if let new = activeProject?.allLines.first(where: { $0.id == fid })?.takes.last(where: { !before.contains($0.id) }) {
                togglePlayback(of: new)
                return
            }
        }
        if let take = activeProject?.allLines.first(where: { $0.id == fid })?.selectedTake {
            togglePlayback(of: take)
        } else {
            showToast("这句还没有录音")
        }
    }

    /// Reads the whole focused sentence aloud as an example to imitate, pausing any recording first.
    func toggleDemoOfCurrentLine() {
        if demo.isActive {
            demo.stop()
        } else if demo.hasNaturalVoice || demo.downloadProgress != nil {
            playDemoOfCurrentLine()
        } else if lineToDemonstrate != nil {
            pauseForDemo()
            demo.offersDownload = true
        }
    }

    /// Reads the sentence in this voice, or stops if that is what is playing.
    func toggleDemo(voice: NarratorVoice) {
        if demo.isActive, demo.activeVoice != voice { demo.stop() }
        narratorVoice = voice
        toggleDemoOfCurrentLine()
    }

    func playDemoOfCurrentLine() {
        guard let line = lineToDemonstrate else { return }
        player.stop()
        pronunciation.stop()
        pauseForDemo()
        demo.play(line.spokenText, voice: narratorVoice) { [weak self] in
            self?.showToast("自然语音暂时不可用，改用系统语音")
        }
        prepareDemos()
    }

    func downloadNaturalVoice() {
        demo.download { [weak self] error in
            if let error {
                self?.errorMessage = "自然语音下载失败：\(error.localizedDescription)\n\n再次下载会从中断处继续。"
            } else {
                self?.showToast("自然语音已就绪，按 S 试听")
            }
        }
    }

    private var lineToDemonstrate: ScriptLine? {
        guard recordsByLine else { return nil }
        return activeProject?.allLines.first { $0.id == focusedLineId } ?? activeProject?.promptLines.first
    }

    private func pauseForDemo() {
        guard currentSessionId != nil, !recorder.isCapturePaused else { return }
        recorder.togglePause()
        commitPass()
        showToast("已暂停录音，听完按空格继续")
    }

    /// Gets the focused sentence and the next two ready, then the focused one in the other voices to compare.
    private func prepareDemos() {
        guard !isProcessingAI, let line = lineToDemonstrate, let lines = activeProject?.promptLines else { return }
        let following = lines.drop { $0.id != line.id }.dropFirst().prefix(2)
        let others = NarratorVoice.allCases.filter { $0 != narratorVoice }
        demo.prepare(([line] + following).map { ($0.spokenText, narratorVoice) } + others.map { (line.spokenText, $0) })
    }

    func speakLookupWord(_ entry: PronunciationEntry) {
        demo.stop()
        let sid = currentSessionId
        pronunciation.speak(word: entry.word, language: entry.language) { [weak self] muted in
            guard let self else { return }
            if self.recorder.isRecording {
                self.recorder.setTemporarilyMuted(muted)
                if let sid {
                    self.appendEvent(
                        sessionId: sid,
                        timestamp: self.recorder.currentTimestamp,
                        kind: muted ? .lookupMuteStart(entry.word) : .lookupMuteEnd
                    )
                }
            }
        }
    }

    private func appendEvent(sessionId: UUID, timestamp: Double, kind: EventKind) {
        guard let idx = activeProjectIndex else { return }
        let event = RecordingEvent(sessionId: sessionId, timestamp: timestamp, kind: kind)
        projects[idx].events.append(event)
    }

    // MARK: - AI Pipeline

    /// Runs heavy synchronous audio work away from the main thread, so the window keeps responding.
    private func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }

    /// Converts recordings to 16 kHz and finds the speech in each, a few at a time (one thread each).
    private func detectSpeech(
        in recordings: [(id: UUID, source: URL, wav16k: URL)],
        tools: BundledTools
    ) async throws -> [UUID: [SpeechSegment]] {
        try await withThrowingTaskGroup(of: (UUID, [SpeechSegment]).self) { group in
            var next = 0
            func startNext() {
                guard next < recordings.count else { return }
                let item = recordings[next]
                next += 1
                group.addTask {
                    try Task.checkCancellation()
                    try AudioResampler.resampleTo16kMonoWAV(inputURL: item.source, outputURL: item.wav16k)
                    let speech = try await SileroVADService().detectSpeechSegments(wav16kURL: item.wav16k, tools: tools)
                    return (item.id, SileroVADService.mergeCloseSegments(speech, maxGap: 0.28))
                }
            }
            for _ in 0..<4 { startNext() }
            var result: [UUID: [SpeechSegment]] = [:]
            for try await (id, speech) in group {
                result[id] = speech
                startNext()
            }
            return result
        }
    }

    private func audioURLs(of project: Project) -> [UUID: URL] {
        Dictionary(project.sessions.map { ($0.id, store.sessionAudioURL(for: $0, in: project.id)) }, uniquingKeysWith: { a, _ in a })
    }

    private enum AIRunError: LocalizedError {
        case scriptChanged
        var errorDescription: String? { "处理期间脚本被修改，这次结果没有应用，请重新运行。" }
    }

    func runSmartAICut() {
        guard !isProcessingAI else { return }
        stopRecordingSession()
        guard let projectSnapshot = activeProject else { return }
        guard !projectSnapshot.sessions.isEmpty else {
            errorMessage = "当前项目还没有录音，请先录制音频。"
            return
        }
        guard let tools = BundledTools.locate() else {
            errorMessage = "未找到内置的本地 AI 模型组件（whisper-cli / Silero VAD）。"
            return
        }

        isProcessingAI = true
        aiProgress = 0.02
        aiStatusText = "准备本地 AI 引擎…"

        aiTask = Task {
            do {
                var updatedProject = projectSnapshot
                let choices = UserTakeChoices(from: projectSnapshot)
                let totalSessions = max(1, updatedProject.sessions.count)
                let tempDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("miarec_ai_\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: tempDir) }

                let prompt = WhisperASRService.buildBilingualPrompt(from: updatedProject)

                // Recordings recognised by an earlier run are reused; only new ones go through the engines.
                let usesSenseVoiceOnly = updatedProject.mode == .scripted && tools.hasSenseVoice
                let cache = store.recognitionCache(for: updatedProject.id)
                var keys: [UUID: String] = [:]
                var recognitions: [UUID: SessionRecognition] = [:]
                for session in updatedProject.sessions {
                    guard let audio = RecognitionCache.fingerprint(of: store.sessionAudioURL(for: session, in: updatedProject.id)) else { continue }
                    let key = RecognitionCache.key(
                        usesSenseVoiceOnly ? ["sense-voice", audio] : ["whisper", audio, prompt, String(tools.hasSenseVoice)],
                        model: usesSenseVoiceOnly ? tools.senseVoiceModelURL : tools.whisperModelURL
                    )
                    keys[session.id] = key
                    recognitions[session.id] = cache.load(SessionRecognition.self, key: key)
                }

                let newSessions = updatedProject.sessions.filter { recognitions[$0.id] == nil }
                if !newSessions.isEmpty {
                    aiStatusText = "检测有效人声…"
                    let speech = try await detectSpeech(
                        in: newSessions.map { ($0.id, store.sessionAudioURL(for: $0, in: updatedProject.id), tempDir.appendingPathComponent("\($0.id.uuidString)_16k.wav")) },
                        tools: tools
                    )
                    aiProgress = 0.10
                    for (sIdx, session) in newSessions.enumerated() {
                        try Task.checkCancellation()
                        let base = 0.10 + 0.65 * Double(sIdx) / Double(newSessions.count)
                        let span = 0.65 / Double(newSessions.count)
                        let wav16URL = tempDir.appendingPathComponent("\(session.id.uuidString)_16k.wav")
                        let mergedVAD = speech[session.id] ?? []

                        let svSegments: [ASRSegment]
                        let asrSegments: [ASRSegment]
                        if usesSenseVoiceOnly {
                            // Fast CTC-Primary mode: literal 60ms SenseVoiceSmall timestamps catch every
                            // stutter/repeat accurately and run ~7-8x faster than full-audio Whisper Pass 1.
                            // Whisper Metal runs ONLY in Pass 2 on gaps/suspect lines!
                            aiStatusText = "SenseVoice CTC 快速双语识别中…"
                            svSegments = try await senseVoiceService.transcribe(
                                wav16kURL: wav16URL,
                                vadSegments: mergedVAD,
                                tools: tools,
                                progress: { [weak self] frac in
                                    Task { @MainActor in
                                        self?.aiProgress = base + span * frac
                                    }
                                }
                            )
                            asrSegments = svSegments
                        } else {
                            aiStatusText = "Whisper 本地双语识别中…"
                            let wSvc = asrService
                            let svSvc = senseVoiceService
                            async let svTask: [ASRSegment] = {
                                guard tools.hasSenseVoice else { return [] }
                                return (try? await svSvc.transcribe(
                                    wav16kURL: wav16URL,
                                    vadSegments: mergedVAD,
                                    tools: tools
                                )) ?? []
                            }()
                            async let whisperTask: [ASRSegment] = wSvc.transcribe(
                                wav16kURL: wav16URL,
                                vadSegments: mergedVAD,
                                prompt: prompt,
                                tools: tools,
                                progress: { [weak self] frac in
                                    Task { @MainActor in
                                        self?.aiProgress = base + span * frac
                                    }
                                }
                            )
                            (svSegments, asrSegments) = try await (svTask, whisperTask)
                        }
                        let result = SessionRecognition(speech: mergedVAD, primary: asrSegments, secondary: svSegments)
                        recognitions[session.id] = result
                        // An engine that fails can return nothing; don't let that stick
                        let isComplete = !asrSegments.isEmpty && (!svSegments.isEmpty || !tools.hasSenseVoice)
                        if isComplete, let key = keys[session.id] { cache.save(result, key: key) }
                    }
                }

                var secondaryBySession: [UUID: [ASRSegment]] = [:]
                for (sIdx, session) in updatedProject.sessions.enumerated() {
                    try Task.checkCancellation()
                    let recognition = recognitions[session.id] ?? SessionRecognition(speech: [], primary: [], secondary: [])
                    if !recognition.secondary.isEmpty { secondaryBySession[session.id] = recognition.secondary }

                    aiStatusText = "CTC 融合对齐、去重与子句拼接…"
                    updatedProject = try await offMain { [updatedProject] in
                        var p = updatedProject
                        let secondary = recognition.secondary.isEmpty ? nil : recognition.secondary
                        if LineRecording.isLineRecorded(sessionId: session.id, in: p) {
                            LineRecording.polish(
                                project: &p,
                                sessionId: session.id,
                                asrSegments: recognition.primary,
                                secondaryASRSegments: secondary
                            )
                        } else {
                            ScriptAligner.alignSession(
                                project: &p,
                                sessionId: session.id,
                                asrSegments: recognition.primary,
                                secondaryASRSegments: secondary,
                                vadSegments: recognition.speech
                            )
                        }
                        return p
                    }
                    aiProgress = 0.75 + 0.05 * Double(sIdx + 1) / Double(totalSessions)
                }

                aiStatusText = "正在进行脚本条件二阶段精修…"
                let pid = updatedProject.id
                await ScriptConditionedRefiner.refineProject(
                    &updatedProject,
                    tools: tools,
                    secondaryBySession: secondaryBySession,
                    cache: cache,
                    sessionURLProvider: { [store] session in
                        store.sessionAudioURL(for: session, in: pid)
                    },
                    progress: { [weak self] text, frac in
                        Task { @MainActor in
                            self?.aiStatusText = text
                            self?.aiProgress = 0.80 + frac * 0.16
                        }
                    }
                )

                aiStatusText = "正在吸附边界并检查疑点…"
                let urls = audioURLs(of: updatedProject)
                updatedProject = try await offMain { [updatedProject] in
                    var p = updatedProject
                    AudioBoundaryRefiner.refineProject(&p) { urls[$0.id]! }
                    TakeQualityScorer.scoreProject(&p) { urls[$0.id]! }
                    TimelineEditModel.preferChapterRecordings(in: &p)
                    LineRecording.finishPolish(in: &p)
                    choices.restore(in: &p)
                    TimelineEditModel.materializeEditableSpans(in: &p) { urls[$0.id]! }
                    TimelineEditModel.analyzeProjectWarnings(&p) { urls[$0.id]! }
                    return p
                }

                try Task.checkCancellation()
                cache.pruneUnused()

                // Look up by id so the result is kept even if the user switched to another project meanwhile.
                if let idx = projects.firstIndex(where: { $0.id == updatedProject.id }) {
                    let previous = projects[idx].chapters
                    guard UserTakeChoices.merge(aiResult: updatedProject, startedFrom: projectSnapshot, into: &projects[idx]) else {
                        throw AIRunError.scriptChanged
                    }
                    if activeProjectId == updatedProject.id { pushUndoSnapshot(previous) }
                    updatedProject = projects[idx]
                    try? store.save(updatedProject)
                    if activeProjectId == updatedProject.id {
                        showFullRaw = updatedProject.isManualCutOnly
                        for s in updatedProject.sessions {
                            ensureSessionWaveformLoaded(s.id, force: true)
                        }
                    }
                }

                let warnCount = updatedProject.chapters.reduce(0) { $0 + $1.activeWarningCount }
                aiProgress = 1.0
                aiStatusText = "AI 处理完成"
                showToast(warnCount > 0 ? "AI 处理完成，发现 \(warnCount) 处建议复核" : "AI 处理完成，全部通过检查")
            } catch {
                // Each engine reports being stopped in its own way
                if Task.isCancelled { showToast("已取消 AI 处理") } else { errorMessage = error.localizedDescription }
            }

            isProcessingAI = false
            aiTask = nil
        }
    }

    func runQuickSilenceTrim() {
        guard !isProcessingAI else { return }
        stopRecordingSession()
        guard let projectSnapshot = activeProject else { return }
        guard let lastSession = projectSnapshot.sessions.last else {
            errorMessage = "当前项目还没有录音。"
            return
        }
        guard let tools = BundledTools.locate() else {
            errorMessage = "未找到内置的 Silero VAD 模型。"
            return
        }

        isProcessingAI = true
        aiProgress = 0.2
        aiStatusText = "快速检测静音片段…"

        aiTask = Task {
            do {
                let tempWAV = FileManager.default.temporaryDirectory
                    .appendingPathComponent("miarec_vad_\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: tempWAV) }

                let sourceURL = store.sessionAudioURL(for: lastSession, in: projectSnapshot.id)
                try await offMain { try AudioResampler.resampleTo16kMonoWAV(inputURL: sourceURL, outputURL: tempWAV) }
                let segs = try await vadService.detectSpeechSegments(wav16kURL: tempWAV, tools: tools)
                let merged = SileroVADService.mergeCloseSegments(segs, maxGap: 0.25)

                let urls = audioURLs(of: projectSnapshot)
                let updated = try await offMain {
                    var p = projectSnapshot
                    ScriptAligner.applyQuickSilenceTrim(project: &p, sessionId: lastSession.id, vadSegments: merged)
                    UserTakeChoices(from: projectSnapshot).restore(in: &p)
                    TakeQualityScorer.scoreProject(&p) { urls[$0.id]! }
                    TimelineEditModel.materializeEditableSpans(in: &p) { urls[$0.id]! }
                    TimelineEditModel.analyzeProjectWarnings(&p) { urls[$0.id]! }
                    return p
                }
                try Task.checkCancellation()
                if let idx = activeProjectIndex, projects[idx].id == updated.id {
                    let previous = projects[idx].chapters
                    guard UserTakeChoices.merge(aiResult: updated, startedFrom: projectSnapshot, into: &projects[idx]) else {
                        throw AIRunError.scriptChanged
                    }
                    pushUndoSnapshot(previous)
                    try? store.save(projects[idx])
                    ensureSessionWaveformLoaded(lastSession.id, force: true)
                }
                showToast("已切分 \(merged.count) 个有效人声片段")
            } catch {
                if Task.isCancelled { showToast("已取消") } else { errorMessage = error.localizedDescription }
            }
            isProcessingAI = false
            aiProgress = 0
            aiTask = nil
        }
    }

    func cancelAIProcessing() {
        senseVoiceService.cancel()
        asrService.cancel()
        aiTask?.cancel()
    }

    // MARK: - Undo / Redo & Interactive Waveform Editing

    func clearUndoHistory() {
        undoStack.removeAll()
        redoStack.removeAll()
        canUndo = false
        canRedo = false
    }

    private func pushUndoSnapshot(_ chapters: [Chapter]) {
        undoStack.append(chapters)
        if undoStack.count > 40 { undoStack.removeFirst() }
        redoStack.removeAll()
        canUndo = true
        canRedo = false
    }

    func performUndoableEdit(_ toast: String? = nil, _ mutate: (inout Project) -> Void) {
        guard let idx = activeProjectIndex else { return }
        pushUndoSnapshot(projects[idx].chapters)

        mutate(&projects[idx])
        projects[idx].updatedAt = Date()
        try? store.save(projects[idx])
        if let toast { showToast(toast) }
    }

    func undoEdit() {
        guard let idx = activeProjectIndex, let prev = undoStack.popLast() else { return }
        redoStack.append(projects[idx].chapters)
        projects[idx].chapters = prev
        projects[idx].updatedAt = Date()
        try? store.save(projects[idx])
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        showToast("已撤销")
    }

    func redoEdit() {
        guard let idx = activeProjectIndex, let next = redoStack.popLast() else { return }
        undoStack.append(projects[idx].chapters)
        projects[idx].chapters = next
        projects[idx].updatedAt = Date()
        try? store.save(projects[idx])
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        showToast("已重做")
    }

    func ensureSessionWaveformLoaded(_ sessionId: UUID, force: Bool = false) {
        if !force && peakCaches[sessionId] != nil { return }
        guard !loadingWaveformSessions.contains(sessionId),
              let url = sessionURL(forSessionId: sessionId) else { return }
        loadingWaveformSessions.insert(sessionId)
        Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                SessionPeakCache.build(from: url, peaksPerSecond: 200.0)
            }.value
            guard let self else { return }
            self.loadingWaveformSessions.remove(sessionId)
            if let built {
                self.peakCaches[sessionId] = built.cache
                self.envelopes[sessionId] = built.envelope
            }
        }
    }

    func updateClipBounds(
        chapterId: UUID,
        lineId: UUID,
        takeId: UUID,
        spanId: UUID,
        newStart: Double,
        newEnd: Double,
        isLeftEdge: Bool,
        audition: Bool = true
    ) {
        let clampedStart = max(0, newStart)
        let clampedEnd = max(clampedStart + 0.08, newEnd)
        var targetSessionId: UUID?
        var targetURL: URL?

        performUndoableEdit { project in
            guard let ci = project.chapters.firstIndex(where: { $0.id == chapterId }),
                  let li = project.chapters[ci].lines.firstIndex(where: { $0.id == lineId }),
                  let ti = project.chapters[ci].lines[li].takes.firstIndex(where: { $0.id == takeId }) else { return }
            var take = project.chapters[ci].lines[li].takes[ti]
            TimelineEditModel.materializeSpansIfNeeded(take: &take, envelope: self.envelopes[take.sessionId])
            guard let si = take.spans.firstIndex(where: { $0.id == spanId }) else { return }

            take.spans[si].startTime = clampedStart
            take.spans[si].endTime = clampedEnd
            take.spans.sort { $0.startTime < $1.startTime }
            take.trimStart = take.spans.first?.startTime ?? clampedStart
            take.trimEnd = take.spans.last?.endTime ?? clampedEnd
            take.startTime = min(take.startTime, take.trimStart)
            take.endTime = max(take.endTime, take.trimEnd)
            take.isManuallyEdited = true
            take.hardMaxEnd = nil
            project.chapters[ci].lines[li].takes[ti] = take
            // Auto-clear tight-edge warnings once the user manually tunes the boundary
            project.chapters[ci].lines[li].warnings.removeAll { $0.kind == .tightEdge }
            targetSessionId = take.sessionId
        }

        editorPlayheadTime = isLeftEdge ? clampedStart : max(clampedStart, clampedEnd - 0.5)
        editorPlayheadSessionId = targetSessionId
        selectedClipSpanId = spanId

        if audition && autoAuditionOnEdgeDrag, let sid = targetSessionId {
            targetURL = sessionURL(forSessionId: sid)
            if let url = targetURL {
                player.playEdgeAudition(sessionId: sid, url: url, clipStart: clampedStart, clipEnd: clampedEnd, isLeftEdge: isLeftEdge)
            }
        }
    }

    func deleteClip(chapterId: UUID, lineId: UUID, takeId: UUID, spanId: UUID) {
        performUndoableEdit("已删除片段（⌘Z 可撤销）") { project in
            guard let ci = project.chapters.firstIndex(where: { $0.id == chapterId }),
                  let li = project.chapters[ci].lines.firstIndex(where: { $0.id == lineId }),
                  let ti = project.chapters[ci].lines[li].takes.firstIndex(where: { $0.id == takeId }) else { return }
            var take = project.chapters[ci].lines[li].takes[ti]
            TimelineEditModel.materializeSpansIfNeeded(take: &take, envelope: self.envelopes[take.sessionId])
            take.spans.removeAll { $0.id == spanId }
            take.isManuallyEdited = true
            if take.spans.isEmpty {
                project.chapters[ci].lines[li].takes.remove(at: ti)
                if project.chapters[ci].lines[li].selectedTakeId == takeId {
                    project.chapters[ci].lines[li].selectedTakeId = project.chapters[ci].lines[li].takes.last?.id
                }
                if project.chapters[ci].lines[li].isAdLib && project.chapters[ci].lines[li].takes.isEmpty {
                    project.chapters[ci].lines.remove(at: li)
                }
            } else {
                take.spans[take.spans.count - 1].pauseAfterMs = 0
                take.trimStart = take.spans.first!.startTime
                take.trimEnd = take.spans.last!.endTime
                project.chapters[ci].lines[li].takes[ti] = take
            }
        }
        if selectedClipSpanId == spanId {
            selectedClipSpanId = nil
        }
    }

    func addClipByBoxSelect(
        chapterId: UUID,
        sessionId: UUID,
        startTime: Double,
        endTime: Double,
        paragraphLineIds: [UUID]
    ) {
        let s = max(0, startTime)
        let e = max(s + 0.12, endTime)
        let newSpanId = UUID()
        performUndoableEdit("已新增片段（\(String(format: "%.1fs", e - s))）") { project in
            guard let ci = project.chapters.firstIndex(where: { $0.id == chapterId }) else { return }

            // If a line in this paragraph is unmatched, attach the new clip to that line!
            // The focused line wins, so the user can choose which sentence the next selection belongs to.
            let unmatched = project.chapters[ci].lines.indices.filter {
                let l = project.chapters[ci].lines[$0]
                return paragraphLineIds.contains(l.id) && !l.isNoteOnly && !l.isAdLib && l.selectedTake == nil
            }
            if let unmatchedIdx = unmatched.first(where: { project.chapters[ci].lines[$0].id == self.focusedLineId }) ?? unmatched.first {
                let newSpan = AudioSpan(id: newSpanId, startTime: s, endTime: e, pauseAfterMs: 0)
                let newTake = Take(
                    sessionId: sessionId,
                    startTime: s,
                    endTime: e,
                    trimStart: s,
                    trimEnd: e,
                    spans: [newSpan],
                    isManuallyEdited: true,
                    transcript: project.chapters[ci].lines[unmatchedIdx].spokenText
                )
                project.chapters[ci].lines[unmatchedIdx].takes.append(newTake)
                project.chapters[ci].lines[unmatchedIdx].selectedTakeId = newTake.id
                project.chapters[ci].lines[unmatchedIdx].isExcluded = false
                project.chapters[ci].lines[unmatchedIdx].warnings.removeAll { $0.kind == .missingWords }
                return
            }

            // Otherwise insert a standalone manual clip line in chronological position
            let span = AudioSpan(id: newSpanId, startTime: s, endTime: e, pauseAfterMs: 0)
            let take = Take(
                sessionId: sessionId,
                startTime: s,
                endTime: e,
                trimStart: s,
                trimEnd: e,
                spans: [span],
                isManuallyEdited: true,
                transcript: "手动补充片段"
            )
            let newLine = ScriptLine(
                chapterId: chapterId,
                text: "手动补充片段 (\(formatShortDuration(e - s)))",
                spokenText: "",
                isAdLib: true,
                isExcluded: false,
                takes: [take],
                selectedTakeId: take.id
            )
            var insertIdx = project.chapters[ci].lines.count
            for (li, l) in project.chapters[ci].lines.enumerated() {
                if let t = l.selectedTake, t.sessionId == sessionId, t.trimStart > s {
                    insertIdx = li
                    break
                }
            }
            project.chapters[ci].lines.insert(newLine, at: insertIdx)
        }
        selectedClipSpanId = newSpanId
        editorPlayheadTime = s
        editorPlayheadSessionId = sessionId
    }

    func splitClip(chapterId: UUID, lineId: UUID, takeId: UUID, spanId: UUID, at rawTime: Double) {
        var didSplit = false
        var secondSpanId: UUID?
        performUndoableEdit { project in
            guard let ci = project.chapters.firstIndex(where: { $0.id == chapterId }),
                  let li = project.chapters[ci].lines.firstIndex(where: { $0.id == lineId }),
                  let ti = project.chapters[ci].lines[li].takes.firstIndex(where: { $0.id == takeId }) else { return }
            var take = project.chapters[ci].lines[li].takes[ti]
            TimelineEditModel.materializeSpansIfNeeded(take: &take, envelope: self.envelopes[take.sessionId])
            guard let si = take.spans.firstIndex(where: { $0.id == spanId }) else { return }
            let orig = take.spans[si]
            guard rawTime > orig.startTime + 0.08 && rawTime < orig.endTime - 0.08 else { return }

            let left = AudioSpan(id: orig.id, startTime: orig.startTime, endTime: rawTime, pauseAfterMs: 0)
            let rightId = UUID()
            let right = AudioSpan(id: rightId, startTime: rawTime, endTime: orig.endTime, pauseAfterMs: orig.pauseAfterMs)
            take.spans.replaceSubrange(si...si, with: [left, right])
            take.isManuallyEdited = true
            project.chapters[ci].lines[li].takes[ti] = take
            secondSpanId = rightId
            didSplit = true
        }
        if didSplit {
            selectedClipSpanId = secondSpanId
            showToast("已切开片段（⌫ 删除选中块，⌘Z 撤销）")
        } else {
            showToast("请先将播放头点在片段内部再切开")
        }
    }

    func mergeWithNextClip(chapterId: UUID, lineId: UUID, takeId: UUID, spanId: UUID) {
        performUndoableEdit("已合并相邻片段") { project in
            guard let ci = project.chapters.firstIndex(where: { $0.id == chapterId }),
                  let li = project.chapters[ci].lines.firstIndex(where: { $0.id == lineId }),
                  let ti = project.chapters[ci].lines[li].takes.firstIndex(where: { $0.id == takeId }) else { return }
            var take = project.chapters[ci].lines[li].takes[ti]
            TimelineEditModel.materializeSpansIfNeeded(take: &take, envelope: self.envelopes[take.sessionId])
            take.spans.sort { $0.startTime < $1.startTime }
            guard let si = take.spans.firstIndex(where: { $0.id == spanId }), si + 1 < take.spans.count else { return }
            let cur = take.spans[si]
            let next = take.spans[si + 1]
            let merged = AudioSpan(id: cur.id, startTime: cur.startTime, endTime: max(cur.endTime, next.endTime), pauseAfterMs: next.pauseAfterMs)
            take.spans.replaceSubrange(si...(si + 1), with: [merged])
            take.trimStart = take.spans.first!.startTime
            take.trimEnd = take.spans.last!.endTime
            take.isManuallyEdited = true
            project.chapters[ci].lines[li].takes[ti] = take
        }
    }

    func resetTakeToAIBoundaries(chapterId: UUID, lineId: UUID, takeId: UUID) {
        performUndoableEdit("已恢复 AI 原始边界") { project in
            guard let ci = project.chapters.firstIndex(where: { $0.id == chapterId }),
                  let li = project.chapters[ci].lines.firstIndex(where: { $0.id == lineId }),
                  let ti = project.chapters[ci].lines[li].takes.firstIndex(where: { $0.id == takeId }),
                  let orig = project.chapters[ci].lines[li].takes[ti].aiOriginalSpans,
                  !orig.isEmpty else { return }
            var take = project.chapters[ci].lines[li].takes[ti]
            take.spans = orig
            take.trimStart = orig.first!.startTime
            take.trimEnd = orig.last!.endTime
            take.isManuallyEdited = false
            project.chapters[ci].lines[li].takes[ti] = take
        }
    }

    func setClipPauseAfter(chapterId: UUID, lineId: UUID, takeId: UUID, spanId: UUID, pauseMs: Int?) {
        performUndoableEdit(pauseMs == nil ? "已恢复默认停顿" : "已设停顿 \(pauseMs!)ms") { project in
            guard let ci = project.chapters.firstIndex(where: { $0.id == chapterId }),
                  let li = project.chapters[ci].lines.firstIndex(where: { $0.id == lineId }),
                  let ti = project.chapters[ci].lines[li].takes.firstIndex(where: { $0.id == takeId }) else { return }
            var take = project.chapters[ci].lines[li].takes[ti]
            let spans = take.effectiveSpans
            if let si = spans.firstIndex(where: { $0.id == spanId }), si < spans.count - 1 {
                TimelineEditModel.materializeSpansIfNeeded(take: &take, envelope: self.envelopes[take.sessionId])
                if let msi = take.spans.firstIndex(where: { $0.id == spanId }) {
                    take.spans[msi].pauseAfterMs = pauseMs ?? 0
                    take.isManuallyEdited = true
                    project.chapters[ci].lines[li].takes[ti] = take
                }
            } else {
                project.chapters[ci].lines[li].customPauseAfterMs = pauseMs
            }
        }
    }

    func dismissWarnings(chapterId: UUID, lineIds: [UUID]) {
        let idSet = Set(lineIds)
        performUndoableEdit("已确认无误") { project in
            guard let ci = project.chapters.firstIndex(where: { $0.id == chapterId }) else { return }
            for li in project.chapters[ci].lines.indices where idSet.contains(project.chapters[ci].lines[li].id) {
                project.chapters[ci].lines[li].warningsDismissed = true
            }
        }
    }

    func totalActiveWarningCount(in project: Project) -> Int {
        project.chapters.reduce(0) { $0 + $1.activeWarningCount }
    }

    func jumpToNextWarning() {
        guard let project = activeProject else { return }
        var allWarnTargets: [(chapterId: UUID, lineId: UUID, timestamp: Double?)] = []
        for ch in project.chapters {
            for line in ch.lines {
                if let w = line.activeWarnings.first {
                    allWarnTargets.append((ch.id, line.id, w.timestamp ?? line.selectedTake?.trimStart))
                }
            }
        }
        guard !allWarnTargets.isEmpty else {
            showToast("太棒了！没有待检查的疑点")
            return
        }
        let nextIdx: Int
        if let curLine = focusedLineId, let pos = allWarnTargets.firstIndex(where: { $0.lineId == curLine }) {
            nextIdx = (pos + 1) % allWarnTargets.count
        } else {
            nextIdx = 0
        }
        let target = allWarnTargets[nextIdx]
        showFullRaw = false // paragraph ids below belong to the clip-focused view
        selectedChapterId = target.chapterId
        focusedLineId = target.lineId
        if let chIdx = project.chapters.firstIndex(where: { $0.id == target.chapterId }) {
            let paragraphs = TimelineEditModel.buildChapterParagraphs(
                chapter: project.chapters[chIdx],
                chapterIndex: chIdx,
                allChapters: project.chapters,
                sessions: project.sessions,
                envelopes: envelopes
            )
            if let p = paragraphs.first(where: { $0.lineIds.contains(target.lineId) }) {
                selectedParagraphId = p.id
                editorPlayheadSessionId = p.sessionId
                editorPlayheadTime = target.timestamp ?? p.startTime
                if let clip = p.clips.first(where: { $0.lineId == target.lineId }) {
                    selectedClipSpanId = clip.spanId
                }
            }
        }
    }

    func playEditedChapter(_ chapter: Chapter) {
        guard let project = activeProject else { return }
        let playId = "chapter-\(chapter.id.uuidString)"
        if player.isPlaying && player.currentPlayingID == playId {
            player.stop()
            return
        }
        var clips: [EditableClipRef] = []
        for line in chapter.lines where !line.isNoteOnly && !line.isExcluded {
            guard let take = line.selectedTake else { continue }
            let spans = take.effectiveSpans
            for (si, sp) in spans.enumerated() {
                clips.append(EditableClipRef(
                    chapterId: chapter.id,
                    lineId: line.id,
                    takeId: take.id,
                    spanId: sp.id,
                    sessionId: take.sessionId,
                    startTime: sp.startTime,
                    endTime: sp.endTime,
                    pauseAfterMs: si < spans.count - 1 ? sp.pauseAfterMs : (line.customPauseAfterMs ?? -1),
                    lineText: line.text,
                    isManualAdLib: line.isAdLib,
                    hasWarning: !line.activeWarnings.isEmpty,
                    canResetToAI: false
                ))
            }
        }
        guard !clips.isEmpty else { return }
        player.playEditedClips(
            clips: clips,
            fromRawTime: clips.first!.startTime,
            defaultPauseMs: project.polishSettings.interSentencePauseMs,
            keepsOrder: true,
            sessionURLProvider: { [weak self] sid in self?.sessionURL(forSessionId: sid) },
            paragraphId: nil,
            id: playId
        )
    }

    // MARK: - Helpers

    func sessionURL(for session: RecordingSession) -> URL? {
        guard let pid = activeProjectId else { return nil }
        return store.sessionAudioURL(for: session, in: pid)
    }

    func sessionURL(forSessionId id: UUID) -> URL? {
        guard let project = activeProject,
              let session = project.sessions.first(where: { $0.id == id }) else { return nil }
        return store.sessionAudioURL(for: session, in: project.id)
    }

    func showToast(_ message: String) {
        toastMessage = message
        toastWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.toastMessage = nil
        }
        toastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: item)
    }
}
