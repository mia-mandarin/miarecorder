import AppKit
import MiaCore
import SwiftUI

struct TeleprompterRecordView: View {
    @EnvironmentObject private var appState: AppState
    let project: Project

    @State private var isHoveringTopBar = false
    @State private var activeLookup: PronunciationEntry?
    @State private var lookupAnchorId: Int?
    @State private var keyMonitor: Any?

    var body: some View {
        TeleprompterRecordContent(
            project: project,
            recorder: appState.recorder,
            isHoveringTopBar: $isHoveringTopBar,
            activeLookup: $activeLookup,
            lookupAnchorId: $lookupAnchorId,
            keyMonitor: $keyMonitor
        )
    }
}

private struct TeleprompterRecordContent: View {
    @EnvironmentObject private var appState: AppState
    let project: Project
    @ObservedObject var recorder: AudioRecorder

    @Binding var isHoveringTopBar: Bool
    @Binding var activeLookup: PronunciationEntry?
    @Binding var lookupAnchorId: Int?
    @Binding var keyMonitor: Any?
    @AppStorage("showRecordLineList") private var showLineList = true

    private var spokenLines: [ScriptLine] {
        project.promptLines
    }

    private var currentIndex: Int {
        guard !spokenLines.isEmpty else { return 0 }
        if let fid = appState.focusedLineId,
           let idx = spokenLines.firstIndex(where: { $0.id == fid }) {
            return idx
        }
        return 0
    }

    private var currentLine: ScriptLine? {
        // A punch-in from the editor can target a line outside the script
        if let punch = appState.punchInLineId, let line = project.allLines.first(where: { $0.id == punch }) { return line }
        return spokenLines.isEmpty ? nil : spokenLines[currentIndex]
    }

    private var previousLine: ScriptLine? {
        currentIndex > 0 ? spokenLines[currentIndex - 1] : nil
    }

    private var nextLine: ScriptLine? {
        currentIndex + 1 < spokenLines.count ? spokenLines[currentIndex + 1] : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            topControlBar
                .opacity((recorder.isRecording && !recorder.isPaused && !isHoveringTopBar) ? 0.35 : 1.0)
                .animation(.easeInOut(duration: 0.25), value: isHoveringTopBar)
                .animation(.easeInOut(duration: 0.25), value: recorder.isRecording)
                .onHover { isHoveringTopBar = $0 }

            HStack(spacing: 0) {
            // Center Stage Teleprompter. The ScrollView keeps the stage's intrinsic height (long lines,
            // large fonts) from propagating up and stretching the whole NavigationSplitView past the window.
            GeometryReader { geo in
                ScrollView(.vertical) {
                    Group {
                        if project.mode == .freeform || spokenLines.isEmpty {
                            freeformStage
                        } else {
                            scriptedStage
                        }
                    }
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }

            if showLineList && project.mode == .scripted && !spokenLines.isEmpty {
                Divider().opacity(0.6)
                RecordLineListView(
                    lines: spokenLines,
                    player: appState.player,
                    isRecording: recorder.isRecording && !recorder.isPaused
                )
                .frame(width: 290)
            }
            }

            bottomControlBar
        }
        .background(MiaTheme.canvas)
        .onAppear {
            recorder.refreshInputDevices()
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
    }

    // MARK: - Top Minimal Control Bar

    private var topControlBar: some View {
        HStack(spacing: 16) {
            // Mic selector
            HStack(spacing: 6) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(recorder.isTemporarilyMuted ? MiaTheme.amber : MiaTheme.secondaryText)
                Picker("", selection: Binding(
                    get: { recorder.selectedDeviceUID ?? "" },
                    set: { uid in
                        let resolved = uid.isEmpty ? nil : uid
                        recorder.selectedDeviceUID = resolved
                        AppSettings.shared.preferredInputDeviceUID = resolved
                    }
                )) {
                    Text("系统默认麦克风").tag("")
                    ForEach(recorder.availableDevices) { dev in
                        Text(dev.name).tag(dev.uid)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 210)
                .disabled(recorder.isRecording)
            }

            // Live subtle input level meter + clipping dot
            HStack(spacing: 6) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(MiaTheme.elevated)
                        Capsule()
                            .fill(recorder.isClipping ? Color.red : (recorder.isPaused ? MiaTheme.mutedText : MiaTheme.sage))
                            .frame(width: max(2, geo.size.width * CGFloat(recorder.inputLevelRMS)))
                            .animation(.linear(duration: 0.06), value: recorder.inputLevelRMS)
                    }
                }
                .frame(width: 84, height: 6)

                if recorder.isClipping {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .help("音量过载（爆音）")
                }
                if recorder.isTemporarilyMuted {
                    Text("查词静音中")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MiaTheme.amber)
                }
            }

            Spacer()

            // Headphone monitoring toggle (default OFF)
            Toggle(isOn: Binding(
                get: { recorder.enableMonitoring },
                set: { val in
                    recorder.enableMonitoring = val
                    AppSettings.shared.enableHeadphoneMonitoring = val
                }
            )) {
                Label("返听", systemImage: "headphones")
                    .font(.system(size: 12))
            }
            .toggleStyle(.button)
            .controlSize(.small)

            // Font size controls
            if project.mode == .scripted {
                HStack(spacing: 4) {
                    Button {
                        appState.teleprompterFontSize = max(22, appState.teleprompterFontSize - 3)
                    } label: {
                        Image(systemName: "textformat.size.smaller")
                            .frame(width: 24, height: 22)
                    }
                    .buttonStyle(.borderless)

                    Button {
                        appState.teleprompterFontSize = min(56, appState.teleprompterFontSize + 3)
                    } label: {
                        Image(systemName: "textformat.size.larger")
                            .frame(width: 24, height: 22)
                    }
                    .buttonStyle(.borderless)

                    Button {
                        showLineList.toggle()
                    } label: {
                        Image(systemName: "sidebar.right")
                            .frame(width: 24, height: 22)
                    }
                    .buttonStyle(.borderless)
                    .help(showLineList ? "收起句子列表" : "显示句子列表")
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 14)
    }

    // MARK: - Freeform Stage

    private var freeformStage: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(MiaTheme.accentSoft)
                    .frame(width: 112 + CGFloat(recorder.inputLevelRMS) * 34, height: 112 + CGFloat(recorder.inputLevelRMS) * 34)
                    .animation(.easeOut(duration: 0.08), value: recorder.inputLevelRMS)

                Circle()
                    .fill(recorder.isRecording && !recorder.isPaused ? MiaTheme.accent : MiaTheme.elevated)
                    .frame(width: 78, height: 78)

                Image(systemName: recorder.isPaused ? "pause.fill" : "waveform")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(recorder.isRecording && !recorder.isPaused ? .white : MiaTheme.primaryText)
            }

            Text(recorder.isRecording ? (recorder.isPaused ? "已暂停" : "正在自由录音…") : "无脚本自由录音")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(MiaTheme.primaryText)

            Text("按自己的节奏说即可；录完点击「完成并去剪辑」，本地 AI 会自动分句、去重并清理停顿。")
                .font(.system(size: 14))
                .foregroundStyle(MiaTheme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
        }
        .padding(.horizontal, 40)
    }

    // MARK: - Scripted Teleprompter Stage

    private var scriptedStage: some View {
        VStack(spacing: 28) {
            // Previous sentence preview (dimmed)
            if let prev = previousLine {
                Text(prev.text)
                    .font(.system(size: max(15, appState.teleprompterFontSize * 0.48)))
                    .foregroundStyle(MiaTheme.mutedText)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 72)
                    .onTapGesture {
                        appState.jumpToLine(prev.id)
                    }
            } else {
                Spacer().frame(height: 28)
            }

            // Active sentence with clickable pronunciation lookup words
            if let line = currentLine {
                VStack(spacing: 16) {
                    if let ch = project.chapters.first(where: { $0.id == line.chapterId }),
                       ch.title != "默认章节" {
                        Text(ch.explicitFilename ?? ch.title)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MiaTheme.mutedText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(MiaTheme.elevated, in: Capsule())
                    }

                    clickableLineView(line)
                        .padding(.horizontal, 56)

                    HStack(spacing: 8) {
                        Text("第 \(currentIndex + 1) / \(spokenLines.count) 句")
                            .foregroundStyle(MiaTheme.mutedText)
                        if let pass = appState.currentPass, pass.lineId == line.id {
                            Text("正在录第 \(line.takes.count + 1) 遍")
                                .fontWeight(.medium)
                                .foregroundStyle(MiaTheme.accent)
                            if pass.isChosen {
                                Text("★ 选用这一遍")
                                    .fontWeight(.medium)
                                    .foregroundStyle(MiaTheme.sage)
                            }
                        } else if !line.takes.isEmpty {
                            Text("已录 \(line.takes.count) 遍")
                                .foregroundStyle(MiaTheme.secondaryText)
                        }
                    }
                    .font(.system(size: 12))

                    SentenceDemoBar(demo: appState.demo)

                    Text("轻点任意生词即可查音标并朗读发音（朗读期间自动静音防串音）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MiaTheme.mutedText.opacity(0.8))
                }
            }

            // Next sentence preview (subtle)
            if let next = nextLine {
                Text(next.text)
                    .font(.system(size: max(16, appState.teleprompterFontSize * 0.52)))
                    .foregroundStyle(MiaTheme.secondaryText.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 72)
                    .onTapGesture {
                        appState.jumpToLine(next.id)
                    }
            } else {
                Spacer().frame(height: 28)
            }
        }
        .frame(maxWidth: 920)
    }

    private func clickableLineView(_ line: ScriptLine) -> some View {
        let segments = BilingualText.splitForTeleprompter(text: line.text, noteSpans: line.noteSpans)
        return FlowLayout(horizontalSpacing: 2, verticalSpacing: 8, alignment: .center) {
            ForEach(segments) { seg in
                if seg.isNote {
                    Text(seg.text)
                        .font(.system(size: max(15, appState.teleprompterFontSize * 0.54)).italic())
                        .foregroundStyle(MiaTheme.mutedText)
                        .padding(.horizontal, 4)
                } else if seg.isLookupable {
                    Text(seg.text)
                        .font(.system(size: appState.teleprompterFontSize, weight: .medium))
                        .foregroundStyle(MiaTheme.primaryText)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(
                            lookupAnchorId == seg.id ? MiaTheme.accentSoft : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            let entry = appState.pronunciation.lookup(word: seg.lookupTerm)
                            activeLookup = entry
                            lookupAnchorId = seg.id
                            appState.speakLookupWord(entry)
                        }
                        .popover(isPresented: Binding(
                            get: { lookupAnchorId == seg.id && activeLookup != nil },
                            set: { shown in
                                if !shown && lookupAnchorId == seg.id {
                                    lookupAnchorId = nil
                                    activeLookup = nil
                                }
                            }
                        ), arrowEdge: .bottom) {
                            if let entry = activeLookup {
                                PronunciationPopoverView(entry: entry) {
                                    appState.speakLookupWord(entry)
                                }
                            }
                        }
                } else {
                    Text(seg.text)
                        .font(.system(size: appState.teleprompterFontSize, weight: .medium))
                        .foregroundStyle(MiaTheme.primaryText)
                }
            }
        }
    }

    // MARK: - Bottom Minimal Control Bar

    private var bottomControlBar: some View {
        VStack(spacing: 14) {
            if project.mode == .scripted {
                HStack(spacing: 18) {
                    KeycapBadge(key: "Space", label: "暂停/继续")
                    KeycapBadge(key: "S", label: "示范")
                    KeycapBadge(key: "R", label: "重录本句")
                    KeycapBadge(key: "P", label: "回听")
                    KeycapBadge(key: "G", label: "选用这遍")
                    KeycapBadge(key: "↓ / Enter", label: "下一句")
                }
            }

            HStack(spacing: 16) {
                // Elapsed timer
                HStack(spacing: 7) {
                    Circle()
                        .fill(recorder.isRecording ? (recorder.isPaused ? MiaTheme.amber : MiaTheme.accent) : MiaTheme.mutedText.opacity(0.4))
                        .frame(width: 8, height: 8)
                    Text(formatDuration(recorder.elapsedTime))
                        .font(.system(size: 15, weight: .medium, design: .monospaced))
                        .foregroundStyle(MiaTheme.primaryText)
                }
                .frame(width: 96, alignment: .leading)

                Spacer()

                // Primary Record / Pause / Stop controls
                if !recorder.isRecording {
                    Button {
                        Task { await appState.startRecordingSession() }
                    } label: {
                        HStack(spacing: 8) {
                            Circle().fill(.white).frame(width: 10, height: 10)
                            Text("开始录制")
                                .font(.system(size: 14.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 26)
                        .padding(.vertical, 11)
                        .background(MiaTheme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 12) {
                        Button {
                            appState.toggleRecordingPause()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                                Text(recorder.isPaused ? "继续" : "暂停")
                            }
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(MiaTheme.primaryText)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(MiaTheme.elevated, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        if project.mode == .scripted {
                            Button {
                                appState.markRetakeCurrentLine()
                            } label: {
                                Label("重录本句", systemImage: "arrow.counterclockwise")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(MiaTheme.primaryText)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(MiaTheme.elevated, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                appState.toggleChoiceForCurrentLine()
                            } label: {
                                Label("选用这遍", systemImage: appState.currentPass?.isChosen == true ? "star.fill" : "star")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(MiaTheme.sage)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(MiaTheme.sageSoft, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            appState.stopRecordingSession()
                        } label: {
                            Label("结束", systemImage: "stop.fill")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(MiaTheme.primaryText)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(MiaTheme.elevated, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("结束录音，留在这一页")
                    }
                    .fixedSize()
                }

                Spacer()

                Button {
                    appState.finishRecordingAndEdit()
                } label: {
                    HStack(spacing: 6) {
                        Text(recorder.isRecording ? "完成并去剪辑" : "去剪辑")
                            .font(.system(size: 13.5, weight: .semibold))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(recorder.isRecording ? .white : MiaTheme.primaryText)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(recorder.isRecording ? MiaTheme.accent : MiaTheme.elevated, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 28)
        }
        .padding(.bottom, 22)
        .padding(.top, 10)
    }

    // MARK: - Single-Key Shortcuts

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Ignore when a text field / editor is focused
            if let responder = NSApp.keyWindow?.firstResponder,
               responder is NSTextView || responder is NSTextField {
                return event
            }
            if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                return event
            }
            guard appState.activeMode == .record else { return event }

            switch event.keyCode {
            case 49: // Space -> pause/resume (or start if idle)
                if recorder.isRecording {
                    appState.toggleRecordingPause()
                } else {
                    Task { await appState.startRecordingSession() }
                }
                return nil
            case 125, 36, 76: // Down arrow / Return / Enter -> next line
                appState.advanceToNextLine()
                return nil
            case 126: // Up arrow -> previous line
                appState.moveToPreviousLine()
                return nil
            default:
                if let ch = event.charactersIgnoringModifiers?.lowercased() {
                    if ch == "r" {
                        appState.markRetakeCurrentLine()
                        return nil
                    } else if ch == "s" {
                        appState.toggleDemoOfCurrentLine()
                        return nil
                    } else if ch == "p" {
                        appState.playCurrentLine()
                        return nil
                    } else if ch == "g" {
                        appState.toggleChoiceForCurrentLine()
                        return nil
                    }
                }
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
}

private struct PronunciationPopoverView: View {
    let entry: PronunciationEntry
    let onReplay: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.word)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(MiaTheme.primaryText)
                Spacer()
                Button(action: onReplay) {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(MiaTheme.accent)
                        .padding(6)
                        .background(MiaTheme.accentSoft, in: Circle())
                }
                .buttonStyle(.plain)
                .help("重播发音（自动静音麦克风）")
            }

            if let ipa = entry.ipa {
                Text(ipa)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(MiaTheme.secondaryText)
            }

            if let def = entry.shortDefinition {
                Text(def)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MiaTheme.secondaryText)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("已使用系统离线语音朗读（未在本地词典中找到释义）")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MiaTheme.mutedText)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}
