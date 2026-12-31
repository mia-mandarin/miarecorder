import AppKit
import MiaCore
import SwiftUI
import UniformTypeIdentifiers

struct EditorView: View {
    @EnvironmentObject private var appState: AppState
    let project: Project
    @State private var showPolishPopover = false
    @State private var keyMonitor: Any?

    /// The key monitor captures this view once, when it appears, so `project` goes stale there as soon as a cut or
    /// import changes it. Anything reachable from a shortcut must read the live project instead.
    private var liveProject: Project { appState.activeProject ?? project }

    private var activeChapterIndex: Int {
        if let cid = appState.selectedChapterId,
           let idx = liveProject.chapters.firstIndex(where: { $0.id == cid }) {
            return idx
        }
        return 0
    }

    private var activeChapter: Chapter? {
        guard !liveProject.chapters.isEmpty else { return nil }
        return liveProject.chapters[min(activeChapterIndex, liveProject.chapters.count - 1)]
    }

    private var activeParagraphs: [WaveformParagraph] {
        guard let chapter = activeChapter else { return [] }
        if appState.showFullRaw {
            return TimelineEditModel.buildFullRawParagraphs(
                chapter: chapter,
                allChapters: liveProject.chapters,
                sessions: liveProject.sessions,
                focusedLineId: appState.focusedLineId
            )
        }
        return TimelineEditModel.buildChapterParagraphs(
            chapter: chapter,
            chapterIndex: activeChapterIndex,
            allChapters: liveProject.chapters,
            sessions: liveProject.sessions,
            envelopes: appState.envelopes
        )
    }

    private var visibleParagraphs: [WaveformParagraph] {
        let all = activeParagraphs
        return appState.showWarningsOnly ? all.filter { !$0.warnings.isEmpty } : all
    }

    private var activeParagraph: WaveformParagraph? {
        let all = activeParagraphs
        if let sid = appState.selectedParagraphId,
           let found = all.first(where: { $0.id == sid }) {
            return found
        }
        return all.first
    }

    var body: some View {
        VStack(spacing: 0) {
            editorActionBar

            if appState.isProcessingAI {
                aiProgressBanner
            }

            Divider().opacity(0.6)

            if project.allLines.isEmpty && project.sessions.isEmpty {
                emptyState
            } else if appState.useLegacySentenceView {
                legacySentenceListView
            } else {
                twoLayerWaveformView
            }

            if !project.sessions.isEmpty && !appState.useLegacySentenceView {
                Divider().opacity(0.5)
                shortcutHintBar
            }
        }
        .background(MiaTheme.canvas)
        .onAppear {
            if appState.selectedChapterId == nil {
                appState.selectedChapterId = project.chapters.first?.id
            }
            for s in project.sessions {
                appState.ensureSessionWaveformLoaded(s.id)
            }
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
    }

    /// Every sentence was recorded on its own, so AI only cleans up instead of splitting the recording.
    private var isLineRecorded: Bool {
        !project.sessions.isEmpty && project.sessions.allSatisfy { LineRecording.isLineRecorded(sessionId: $0.id, in: project) }
    }

    // MARK: - Top Toolbar

    private var editorActionBar: some View {
        HStack(spacing: 8) {
            Button {
                appState.runSmartAICut()
            } label: {
                Label(isLineRecorded ? "AI 收尾" : "AI 智能粗剪", systemImage: "sparkles")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(MiaTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(isLineRecorded ? "修剪头尾、去掉口误和长静音、检查漏读；已选用的那一遍不会被换掉" : "识别整段录音并分到每一句；已选用和手动剪过的不会被换掉")
            .disabled(appState.isProcessingAI || project.sessions.isEmpty)

            Button {
                appState.runQuickSilenceTrim()
            } label: {
                Label("快速去静音", systemImage: "scissors")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MiaTheme.primaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(MiaTheme.elevated, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(appState.isProcessingAI || project.sessions.isEmpty)

            Button {
                showPolishPopover.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MiaTheme.primaryText)
                    .frame(width: 28, height: 28)
                    .background(MiaTheme.elevated, in: Circle())
            }
            .buttonStyle(.plain)
            .help("人声优化设置（降噪、响度、句间停顿）")
            .popover(isPresented: $showPolishPopover, arrowEdge: .bottom) {
                polishSettingsPopover
            }

            Button {
                openImportAudioPanel()
            } label: {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MiaTheme.primaryText)
                    .frame(width: 28, height: 28)
                    .background(MiaTheme.elevated, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(appState.isProcessingAI)
            .help("导入已有 .m4a / .wav / .mp3 录音")

            Spacer(minLength: 8)

            // Warning Jump Pill
            let totalWarns = appState.totalActiveWarningCount(in: project)
            if totalWarns > 0 {
                Button {
                    appState.jumpToNextWarning()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                        Text("待检查 \(totalWarns) 处")
                            .font(.system(size: 11.5, weight: .semibold))
                        inlineKeyTag("N", inverted: false)
                    }
                    .foregroundStyle(MiaTheme.amber)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(MiaTheme.amberSoft, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("跳转到下一处 AI 存疑点 (快捷键 N)")
            }

            // Undo / Redo buttons
            HStack(spacing: 4) {
                Button {
                    appState.undoEdit()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11.5))
                        .frame(width: 26, height: 26)
                        .background(MiaTheme.elevated, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!appState.canUndo)
                .help("撤销 (⌘Z)")

                Button {
                    appState.redoEdit()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 11.5))
                        .frame(width: 26, height: 26)
                        .background(MiaTheme.elevated, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!appState.canRedo)
                .help("重做 (⇧⌘Z)")
            }

            // View switcher: Two-layer waveform vs legacy sentence cards
            Picker("", selection: $appState.useLegacySentenceView) {
                Image(systemName: "waveform.path").tag(false).help("分段波形精修")
                Image(systemName: "list.bullet").tag(true).help("逐句列表视图")
            }
            .pickerStyle(.segmented)
            .frame(width: 66)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    // MARK: - Two-Layer Focused Chapter -> Paragraphs View

    private var twoLayerWaveformView: some View {
        VStack(spacing: 0) {
            if let chapter = activeChapter {
                chapterHeaderBar(chapter: chapter)
                Divider().opacity(0.45)

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if visibleParagraphs.isEmpty {
                                VStack(spacing: 10) {
                                    Image(systemName: appState.showWarningsOnly ? "checkmark.seal" : "waveform")
                                        .font(.system(size: 32, weight: .light))
                                        .foregroundStyle(appState.showWarningsOnly ? MiaTheme.sage : MiaTheme.mutedText)
                                    Text(appState.showWarningsOnly ? "本章没有待检查的疑点啦" : "本章暂无音频段落，点击顶部「AI 智能粗剪」或「导入录音」")
                                        .font(.system(size: 13.5))
                                        .foregroundStyle(MiaTheme.secondaryText)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 60)
                            } else {
                                ForEach(visibleParagraphs) { paragraph in
                                    ParagraphWaveformCardView(
                                        player: appState.player,
                                        chapter: chapter,
                                        paragraph: paragraph
                                    )
                                    .id(paragraph.id)
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                        .frame(maxWidth: 1120)
                        .frame(maxWidth: .infinity)
                    }
                    .onChange(of: appState.selectedParagraphId) { _, pid in
                        if let pid {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                proxy.scrollTo(pid, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    private func chapterHeaderBar(chapter: Chapter) -> some View {
        let isPlayingEdited = appState.player.isPlaying && appState.player.playbackMode == .edited
        let isPlayingRaw = appState.player.isPlaying && appState.player.playbackMode == .raw
        let chDur = chapter.exportDuration(polish: project.polishSettings)
        let chPlayId = "chapter-\(chapter.id.uuidString)"
        let isChPlaying = appState.player.isPlaying && appState.player.currentPlayingID == chPlayId

        return HStack(spacing: 8) {
            Text(String(format: "%02d/%02d", activeChapterIndex + 1, max(1, project.chapters.count)))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(MiaTheme.mutedText)

            Text(chapter.explicitFilename ?? chapter.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(MiaTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 190, alignment: .leading)

            Button {
                togglePlayEdited()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isPlayingEdited ? "stop.fill" : "play.fill")
                        .font(.system(size: 9.5))
                    Text(isPlayingEdited ? "停止" : "剪辑")
                        .font(.system(size: 11.5, weight: .semibold))
                    inlineKeyTag("␣", inverted: isPlayingEdited)
                }
                .foregroundStyle(isPlayingEdited ? .white : MiaTheme.accent)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(isPlayingEdited ? MiaTheme.accent : MiaTheme.accentSoft, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(activeParagraph?.clips.isEmpty ?? true)

            Button {
                togglePlayRaw()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isPlayingRaw ? "stop.fill" : "waveform")
                        .font(.system(size: 9.5))
                    Text(isPlayingRaw ? "停止" : "原音")
                        .font(.system(size: 11.5, weight: .medium))
                    inlineKeyTag("⇧␣", inverted: isPlayingRaw)
                }
                .foregroundStyle(isPlayingRaw ? .white : MiaTheme.primaryText)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(isPlayingRaw ? Color.blue.opacity(0.85) : MiaTheme.elevated, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(activeParagraph == nil)

            Spacer(minLength: 6)

            Toggle("完整原音", isOn: $appState.showFullRaw)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .foregroundStyle(MiaTheme.secondaryText)
                .help("显示全部原始录音，便于人工框选任意片段")

            Toggle("仅看疑点", isOn: $appState.showWarningsOnly)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .foregroundStyle(MiaTheme.secondaryText)

            Toggle("松手试听", isOn: $appState.autoAuditionOnEdgeDrag)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .foregroundStyle(MiaTheme.secondaryText)

            Button {
                appState.playEditedChapter(chapter)
            } label: {
                Label(isChPlaying ? "停止" : "试听本章 \(formatDuration(chDur))", systemImage: isChPlaying ? "stop.fill" : "play.circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MiaTheme.primaryText)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(MiaTheme.elevated, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(chDur <= 0)

            HStack(spacing: 3) {
                Button {
                    if activeChapterIndex > 0 {
                        appState.selectedChapterId = project.chapters[activeChapterIndex - 1].id
                        appState.selectedParagraphId = nil
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .background(MiaTheme.elevated, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(activeChapterIndex <= 0)
                .help("上一章")

                Button {
                    if activeChapterIndex + 1 < project.chapters.count {
                        appState.selectedChapterId = project.chapters[activeChapterIndex + 1].id
                        appState.selectedParagraphId = nil
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .background(MiaTheme.elevated, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(activeChapterIndex + 1 >= project.chapters.count)
                .help("下一章")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(MiaTheme.surface.opacity(0.6))
    }

    // MARK: - Legacy Sentence List View (Optional Toggle)

    private var legacySentenceListView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(Array(project.chapters.enumerated()), id: \.element.id) { idx, chapter in
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 8) {
                                Text(String(format: "%02d", idx + 1))
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(MiaTheme.mutedText)
                                Text(chapter.explicitFilename ?? chapter.title)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(MiaTheme.primaryText)
                                Spacer()
                                Text("\(chapter.lines.filter { !$0.isNoteOnly && $0.selectedTake != nil }.count) / \(chapter.lines.filter { !$0.isNoteOnly }.count) 已匹配")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(MiaTheme.mutedText)
                            }
                            .id(chapter.id)

                            ForEach(chapter.lines) { line in
                                SentenceCardView(
                                    player: appState.player,
                                    chapterId: chapter.id,
                                    line: line
                                )
                                .id(line.id)
                            }
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
                .frame(maxWidth: 880)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: appState.selectedChapterId) { _, chapterId in
                if let chapterId {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(chapterId, anchor: .top)
                    }
                }
            }
        }
    }

    // MARK: - Bottom Discoverable Shortcut Hint Bar

    private var shortcutHintBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                KeycapBadge(key: "␣", label: "播/停剪辑")
                KeycapBadge(key: "⇧␣", label: "播/停原音")
                KeycapBadge(key: "S", label: "切开")
                KeycapBadge(key: "⌫", label: "删除")
                KeycapBadge(key: "N", label: "下一个疑点")
                KeycapBadge(key: "⌘Z", label: "撤销")
                Text("拖边缘调边界(⌥自由) · 暗区框选新片段 · 右键菜单更多")
                    .font(.system(size: 11))
                    .foregroundStyle(MiaTheme.mutedText)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 7)
        }
        .background(MiaTheme.surface.opacity(0.85))
    }

    private func inlineKeyTag(_ text: String, inverted: Bool) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .bold, design: .rounded))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                inverted ? Color.white.opacity(0.24) : MiaTheme.surface.opacity(0.8),
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
    }

    // MARK: - Transport & Keyboard Shortcuts

    private func togglePlayEdited() {
        if appState.player.isPlaying && appState.player.playbackMode == .edited {
            appState.player.stop()
            return
        }
        guard let p = activeParagraph else { return }
        guard !p.clips.isEmpty else {
            // Nothing cut here yet: play the source so the shortcut still does something useful
            togglePlayRaw()
            return
        }
        let fromT = (appState.editorPlayheadSessionId == p.sessionId
            && appState.editorPlayheadTime >= p.startTime
            && appState.editorPlayheadTime < p.endTime)
            ? appState.editorPlayheadTime
            : p.startTime
        appState.player.playEditedClips(
            clips: p.clips,
            fromRawTime: fromT,
            defaultPauseMs: liveProject.polishSettings.interSentencePauseMs,
            sessionURLProvider: { [weak appState] sid in appState?.sessionURL(forSessionId: sid) },
            paragraphId: p.id
        )
    }

    private func togglePlayRaw() {
        if appState.player.isPlaying && appState.player.playbackMode == .raw {
            appState.player.stop()
            return
        }
        guard let p = activeParagraph,
              let url = appState.sessionURL(forSessionId: p.sessionId) else { return }
        let fromT = (appState.editorPlayheadSessionId == p.sessionId
            && appState.editorPlayheadTime >= p.startTime
            && appState.editorPlayheadTime < p.endTime - 0.1)
            ? appState.editorPlayheadTime
            : p.startTime
        appState.player.playRawSlice(
            sessionId: p.sessionId,
            url: url,
            startTime: fromT,
            endTime: p.endTime,
            paragraphId: p.id
        )
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard appState.activeMode == .edit, !appState.useLegacySentenceView, !appState.showExportSheet else {
                return event
            }
            if let responder = NSApp.keyWindow?.firstResponder,
               responder is NSTextView || responder is NSTextField {
                return event
            }
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if mods.contains(.command) || mods.contains(.control) {
                return event
            }

            switch event.keyCode {
            case 49: // Space
                if mods.contains(.shift) {
                    togglePlayRaw()
                } else {
                    togglePlayEdited()
                }
                return nil
            case 51, 117: // Delete / ForwardDelete
                if let spanId = appState.selectedClipSpanId,
                   let clip = activeParagraphs.flatMap(\.clips).first(where: { $0.spanId == spanId }) {
                    appState.deleteClip(chapterId: clip.chapterId, lineId: clip.lineId, takeId: clip.takeId, spanId: clip.spanId)
                    return nil
                }
            case 123: // Left arrow
                let step = mods.contains(.shift) ? 1.0 : 0.2
                appState.editorPlayheadTime = max(0, appState.editorPlayheadTime - step)
                return nil
            case 124: // Right arrow
                let step = mods.contains(.shift) ? 1.0 : 0.2
                appState.editorPlayheadTime += step
                return nil
            default:
                break
            }

            guard let chars = event.charactersIgnoringModifiers?.lowercased(), mods.isEmpty else {
                return event
            }
            if chars == "s" {
                if let spanId = appState.selectedClipSpanId,
                   let clip = activeParagraphs.flatMap(\.clips).first(where: { $0.spanId == spanId }) {
                    appState.splitClip(chapterId: clip.chapterId, lineId: clip.lineId, takeId: clip.takeId, spanId: clip.spanId, at: appState.editorPlayheadTime)
                    return nil
                }
            } else if chars == "n" {
                appState.jumpToNextWarning()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    // MARK: - AI Progress & Popover & Empty State

    private var aiProgressBanner: some View {
        HStack(spacing: 12) {
            ProgressView(value: appState.aiProgress)
                .progressViewStyle(.linear)
                .tint(MiaTheme.accent)
                .frame(maxWidth: 260)
            Text(appState.aiStatusText)
                .font(.system(size: 12))
                .foregroundStyle(MiaTheme.secondaryText)
            Spacer()
            Button("取消") {
                appState.cancelAIProcessing()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12))
            .foregroundStyle(MiaTheme.accent)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(MiaTheme.accentSoft.opacity(0.6))
    }

    private var polishSettingsPopover: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("人声优化设置")
                .font(.system(size: 13.5, weight: .semibold))

            Toggle("轻度降噪与低切滤波 (80Hz)", isOn: Binding(
                get: { appState.activeProject?.polishSettings.enableDenoise ?? true },
                set: { val in appState.updateActiveProject { $0.polishSettings.enableDenoise = val } }
            ))
            .font(.system(size: 12.5))

            Toggle("YouTube 标准响度 (-14 LUFS)", isOn: Binding(
                get: { appState.activeProject?.polishSettings.enableLoudnessNorm ?? true },
                set: { val in appState.updateActiveProject { $0.polishSettings.enableLoudnessNorm = val } }
            ))
            .font(.system(size: 12.5))

            VStack(alignment: .leading, spacing: 4) {
                let pauseMs = appState.activeProject?.polishSettings.interSentencePauseMs ?? PolishSettings().interSentencePauseMs
                HStack {
                    Text("默认句间停顿")
                        .font(.system(size: 12.5))
                    Spacer()
                    Text("\(pauseMs) ms")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(MiaTheme.secondaryText)
                }
                Slider(
                    value: Binding(
                        get: { Double(appState.activeProject?.polishSettings.interSentencePauseMs ?? PolishSettings().interSentencePauseMs) },
                        set: { val in appState.updateActiveProject { $0.polishSettings.interSentencePauseMs = Int(val) } }
                    ),
                    in: 0...900,
                    step: 10
                )
            }

            Text("试听与导出使用相同的拼接方式；停顿处为纯静音。降噪与响度仅在导出时应用。")
                .font(.system(size: 11))
                .foregroundStyle(MiaTheme.mutedText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 280)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(MiaTheme.mutedText)
            Text("还没有录音素材")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(MiaTheme.primaryText)
            HStack(spacing: 12) {
                Button("去录音 →") {
                    appState.activeMode = .record
                }
                .buttonStyle(.borderedProminent)
                .tint(MiaTheme.accent)

                Button("导入已有录音") {
                    openImportAudioPanel()
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openImportAudioPanel() {
        let panel = NSOpenPanel()
        panel.title = "导入已有录音文件"
        panel.allowedContentTypes = [.audio, .mpeg4Audio, .wav, .mp3]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        appState.importAudioFiles(panel.urls)
    }
}
