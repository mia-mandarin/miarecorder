import MiaCore
import SwiftUI

struct ParagraphWaveformCardView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var player: AudioPlayer
    let chapter: Chapter
    let paragraph: WaveformParagraph

    @State private var zoomLevel: CGFloat = 1.0

    private var isSelectedParagraph: Bool {
        appState.selectedParagraphId == paragraph.id
    }

    private var paragraphLines: [ScriptLine] {
        let map = Dictionary(uniqueKeysWithValues: chapter.lines.map { ($0.id, $0) })
        return paragraph.lineIds.compactMap { map[$0] }
    }

    private var targetPeakBins: Int {
        max(180, min(900, Int(Double(280) * Double(zoomLevel))))
    }

    private var peaks: [Float] {
        guard let cache = appState.peakCaches[paragraph.sessionId] else { return [] }
        return cache.slicePeaks(startTime: paragraph.startTime, endTime: paragraph.endTime, targetBins: targetPeakBins)
    }

    private var isPlayingEditedThis: Bool {
        player.isPlaying && player.playbackMode == .edited && player.activeParagraphId == paragraph.id
    }

    private var isPlayingRawThis: Bool {
        player.isPlaying && player.playbackMode == .raw && player.activeParagraphId == paragraph.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerRow

            if !paragraph.warnings.isEmpty {
                warningBanner
            }

            if !paragraphLines.isEmpty {
                scriptStrip
            }

            if appState.peakCaches[paragraph.sessionId] == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在生成高清波形…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MiaTheme.mutedText)
                }
                .frame(maxWidth: .infinity, minHeight: 88)
                .background(MiaTheme.elevated.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .onAppear {
                    appState.ensureSessionWaveformLoaded(paragraph.sessionId)
                }
            } else {
                InteractiveWaveformCanvas(
                    player: player,
                    paragraph: paragraph,
                    zoomLevel: $zoomLevel,
                    peaks: peaks,
                    envelope: appState.envelopes[paragraph.sessionId]
                )
            }
        }
        .padding(15)
        .background(MiaTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    !paragraph.warnings.isEmpty
                        ? MiaTheme.amber.opacity(isSelectedParagraph ? 0.85 : 0.45)
                        : (isSelectedParagraph ? MiaTheme.accent.opacity(0.55) : MiaTheme.hairline),
                    lineWidth: isSelectedParagraph ? 1.5 : 1.0
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            appState.selectedParagraphId = paragraph.id
            appState.editorPlayheadSessionId = paragraph.sessionId
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text(String(format: "段落 %d", paragraph.index + 1))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(MiaTheme.primaryText)

            Text("\(formatRuler(paragraph.startTime)) – \(formatRuler(paragraph.endTime))")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MiaTheme.mutedText)

            if let source = appState.activeProject?.sessions.first(where: { $0.id == paragraph.sessionId })?.sourceFilename {
                Text(source)
                    .font(.system(size: 10.5))
                    .foregroundStyle(MiaTheme.mutedText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 180, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Text("\(paragraph.clips.count) 个高亮片段")
                .font(.system(size: 10.5))
                .foregroundStyle(MiaTheme.secondaryText)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(MiaTheme.elevated, in: Capsule())

            if !paragraph.warnings.isEmpty {
                Label("\(paragraph.warnings.count) 处待查", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MiaTheme.amber)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(MiaTheme.amberSoft, in: Capsule())
            }

            Spacer()

            // Local zoom controls
            HStack(spacing: 3) {
                Button {
                    zoomLevel = max(1.0, zoomLevel - 0.5)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(zoomLevel <= 1.01)

                Text(String(format: "%.1f×", zoomLevel))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(MiaTheme.secondaryText)
                    .frame(width: 30)

                Button {
                    zoomLevel = min(4.0, zoomLevel + 0.5)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(zoomLevel >= 3.99)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(MiaTheme.elevated, in: Capsule())
            .help("缩放当前段落波形（也支持触控板双指捏合）")

            // Compact dual transport buttons
            Button {
                appState.selectedParagraphId = paragraph.id
                if isPlayingEditedThis {
                    player.stop()
                } else {
                    let fromT = (appState.editorPlayheadSessionId == paragraph.sessionId
                        && appState.editorPlayheadTime >= paragraph.startTime
                        && appState.editorPlayheadTime < paragraph.endTime)
                        ? appState.editorPlayheadTime
                        : paragraph.startTime
                    player.playEditedClips(
                        clips: paragraph.clips,
                        fromRawTime: fromT,
                        defaultPauseMs: appState.activeProject?.polishSettings.interSentencePauseMs ?? PolishSettings().interSentencePauseMs,
                        sessionURLProvider: { [weak appState] sid in appState?.sessionURL(forSessionId: sid) },
                        paragraphId: paragraph.id
                    )
                }
            } label: {
                Label(isPlayingEditedThis ? "停止" : "剪辑", systemImage: isPlayingEditedThis ? "stop.fill" : "play.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isPlayingEditedThis ? .white : MiaTheme.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(isPlayingEditedThis ? MiaTheme.accent : MiaTheme.accentSoft, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(paragraph.clips.isEmpty)

            Button {
                appState.selectedParagraphId = paragraph.id
                if isPlayingRawThis {
                    player.stop()
                } else if let url = appState.sessionURL(forSessionId: paragraph.sessionId) {
                    let fromT = (appState.editorPlayheadSessionId == paragraph.sessionId
                        && appState.editorPlayheadTime >= paragraph.startTime
                        && appState.editorPlayheadTime < paragraph.endTime - 0.1)
                        ? appState.editorPlayheadTime
                        : paragraph.startTime
                    player.playRawSlice(
                        sessionId: paragraph.sessionId,
                        url: url,
                        startTime: fromT,
                        endTime: paragraph.endTime,
                        paragraphId: paragraph.id
                    )
                }
            } label: {
                Label(isPlayingRawThis ? "停止" : "原音", systemImage: isPlayingRawThis ? "stop.fill" : "waveform")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isPlayingRawThis ? .white : MiaTheme.primaryText)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(isPlayingRawThis ? Color.blue.opacity(0.85) : MiaTheme.elevated, in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var warningBanner: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(MiaTheme.amber)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(paragraph.warnings.prefix(3)) { w in
                    Text(w.message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MiaTheme.primaryText)
                }
                if paragraph.warnings.count > 3 {
                    Text("另有 \(paragraph.warnings.count - 3) 处提示…")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MiaTheme.secondaryText)
                }
            }
            Spacer()
            Button {
                appState.dismissWarnings(chapterId: chapter.id, lineIds: paragraph.lineIds)
            } label: {
                Label("确认无误", systemImage: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MiaTheme.sage)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(MiaTheme.surface, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(MiaTheme.amberSoft.opacity(0.85), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var scriptStrip: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(paragraphLines) { line in
                let isFocused = (appState.focusedLineId == line.id)
                let isUnmatched = (line.selectedTake == nil && !line.isAdLib)
                let lineHasWarn = !line.activeWarnings.isEmpty

                HStack(alignment: .center, spacing: 8) {
                    if line.isAdLib {
                        Text("补充")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(MiaTheme.sage)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(MiaTheme.sageSoft, in: Capsule())
                    } else if isUnmatched {
                        Text("未匹配")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(MiaTheme.amber)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(MiaTheme.amberSoft, in: Capsule())
                    } else if lineHasWarn {
                        Circle()
                            .fill(MiaTheme.amber)
                            .frame(width: 6, height: 6)
                    }

                    Text(line.text)
                        .font(.system(size: 13.5, weight: isFocused ? .semibold : .regular))
                        .foregroundStyle(isUnmatched ? MiaTheme.amber : (line.isExcluded ? MiaTheme.mutedText : MiaTheme.primaryText))
                        .strikethrough(line.isExcluded)
                        .lineLimit(2)

                    Spacer(minLength: 6)

                    if !line.isAdLib {
                        Button {
                            appState.activeMode = .record
                            Task { await appState.startRecordingSession(punchInForLineId: line.id) }
                        } label: {
                            Image(systemName: "mic")
                                .font(.system(size: 10.5))
                                .foregroundStyle(MiaTheme.secondaryText)
                                .frame(width: 22, height: 22)
                                .background(MiaTheme.elevated, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("补录本句")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    isFocused ? MiaTheme.accentSoft.opacity(0.65) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    appState.focusedLineId = line.id
                    appState.selectedParagraphId = paragraph.id
                    if let clip = paragraph.clips.first(where: { $0.lineId == line.id }) {
                        appState.selectedClipSpanId = clip.spanId
                        appState.editorPlayheadSessionId = clip.sessionId
                        appState.editorPlayheadTime = clip.startTime
                    }
                }
            }
        }
    }

    private func formatRuler(_ seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        let m = total / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }
}
