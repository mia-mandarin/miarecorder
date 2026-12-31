import MiaCore
import SwiftUI

struct SentenceCardView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var player: AudioPlayer
    let chapterId: UUID
    let line: ScriptLine

    @State private var isExpanded = false
    @State private var waveformPeaks: [Float] = []
    @State private var loadedTakeId: UUID?

    private var selectedTake: Take? { line.selectedTake }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header row: script text + subtle quick actions
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        if line.isAdLib {
                            Text("临场补充")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(MiaTheme.amber)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(MiaTheme.amberSoft, in: Capsule())
                        }
                        if line.isNoteOnly {
                            Text("注释（不参与朗读）")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(MiaTheme.mutedText)
                        }
                    }

                    Text(line.text)
                        .font(.system(size: 15, weight: line.isNoteOnly ? .regular : .medium))
                        .foregroundStyle(line.isExcluded || line.isNoteOnly ? MiaTheme.mutedText : MiaTheme.primaryText)
                        .strikethrough(line.isExcluded)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 10)

                if !line.isNoteOnly {
                    HStack(spacing: 4) {
                        Button {
                            appState.activeMode = .record
                            Task { await appState.startRecordingSession(punchInForLineId: line.id) }
                        } label: {
                            Image(systemName: "mic")
                                .font(.system(size: 12))
                                .foregroundStyle(MiaTheme.secondaryText)
                                .frame(width: 26, height: 26)
                                .background(MiaTheme.elevated, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("补录本句")

                        Button {
                            mutateLine { $0.isExcluded.toggle() }
                        } label: {
                            Image(systemName: line.isExcluded ? "arrow.uturn.backward" : "eye.slash")
                                .font(.system(size: 12))
                                .foregroundStyle(MiaTheme.secondaryText)
                                .frame(width: 26, height: 26)
                                .background(MiaTheme.elevated, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help(line.isExcluded ? "恢复本句" : "跳过本句")

                        if selectedTake != nil {
                            Button {
                                withAnimation(.easeOut(duration: 0.18)) {
                                    isExpanded.toggle()
                                }
                                if isExpanded { loadWaveformIfNeeded() }
                            } label: {
                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(MiaTheme.secondaryText)
                                    .frame(width: 26, height: 26)
                                    .background(MiaTheme.elevated, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help(isExpanded ? "收起微调" : "展开逐词与波形微调")
                        }
                    }
                }
            }

            // Take pills row
            if !line.isNoteOnly {
                if line.takes.isEmpty {
                    Text("尚未匹配到录音")
                        .font(.system(size: 12))
                        .foregroundStyle(MiaTheme.mutedText)
                } else {
                    FlowLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                        ForEach(Array(line.takes.enumerated()), id: \.element.id) { idx, take in
                            takePill(take: take, index: idx)
                        }
                    }
                }
            }

            // Expanded inline word-mute + lightweight waveform editor
            if isExpanded, let take = selectedTake {
                Divider().opacity(0.6)

                VStack(alignment: .leading, spacing: 12) {
                    if !take.words.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("逐词微调（点击划掉读错的词，播放与导出时自动无缝拼接）")
                                .font(.system(size: 11.5))
                                .foregroundStyle(MiaTheme.secondaryText)

                            FlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                                ForEach(take.words) { word in
                                    wordChip(word: word, takeId: take.id)
                                }
                            }
                        }
                    }

                    VStack(spacing: 6) {
                        LightweightWaveformView(
                            take: take,
                            peaks: waveformPeaks,
                            playheadProgress: playheadProgress(for: take)
                        ) { newStart, newEnd in
                            mutateTake(take.id) { TimelineEditModel.retrim(take: &$0, start: newStart, end: newEnd) }
                        }

                        HStack {
                            Text("\(formatShortDuration(take.trimStart)) – \(formatShortDuration(take.trimEnd))  (\(formatShortDuration(take.duration)))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MiaTheme.mutedText)
                            Spacer()
                            if let q = take.qualityDetails {
                                Text(String(format: "SNR %.0fdB · %@评分 %.0f", q.snrDB, q.hasClipping ? "爆音 · " : "", take.qualityScore ?? 0))
                                    .font(.system(size: 11))
                                    .foregroundStyle(q.hasClipping ? Color.red : MiaTheme.mutedText)
                            }
                            Button {
                                appState.toggleChoice(takeId: take.id, lineId: line.id)
                            } label: {
                                Label(take.isStarred ? "已选用" : "选用这遍", systemImage: take.isStarred ? "star.fill" : "star")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(take.isStarred ? MiaTheme.sage : MiaTheme.secondaryText)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .onChange(of: take.id) { _, _ in
                    loadWaveformIfNeeded(force: true)
                }
            }
        }
        .padding(16)
        .background(MiaTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(MiaTheme.hairline, lineWidth: 1)
        )
    }

    private func takePill(take: Take, index: Int) -> some View {
        let isSelected = (line.selectedTake?.id == take.id)
        let isPlayingThis = player.isPlaying && player.currentPlayingID == "take-\(take.id.uuidString)"
        let isLast = (index == line.takes.count - 1)

        return Button {
            if !isSelected {
                // Switching away from a chosen take moves the choice along with it
                mutateLine { l in
                    if l.takes.contains(where: \.isStarred) { l.chooseTake(take.id) } else { l.selectTake(take.id) }
                }
            }
            appState.togglePlayback(of: take)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isPlayingThis ? "stop.fill" : "play.fill")
                    .font(.system(size: 9))
                Text("Take \(index + 1)")
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                Text(formatShortDuration(take.duration))
                    .font(.system(size: 10.5, design: .monospaced))
                    .opacity(0.75)
                if take.isStarred {
                    Text("★")
                        .foregroundStyle(isSelected ? .white : MiaTheme.sage)
                }
                if take.isAIRecommended && !take.isStarred && line.takes.count > 1 {
                    Text("AI 推荐")
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(isSelected ? Color.white.opacity(0.24) : MiaTheme.sageSoft, in: Capsule())
                        .foregroundStyle(isSelected ? .white : MiaTheme.sage)
                } else if isLast && line.takes.count > 1 {
                    Text("最后一遍")
                        .font(.system(size: 9.5))
                        .opacity(0.78)
                }
            }
            .foregroundStyle(isSelected ? .white : MiaTheme.primaryText)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(isSelected ? MiaTheme.accent : MiaTheme.elevated, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func wordChip(word: WordToken, takeId: UUID) -> some View {
        Button {
            mutateTake(takeId) { TimelineEditModel.setMuted(!word.isMuted, wordId: word.id, take: &$0) }
        } label: {
            Text(word.text)
                .font(.system(size: 13))
                .strikethrough(word.isMuted, color: .red)
                .foregroundStyle(word.isMuted ? Color.red.opacity(0.8) : MiaTheme.primaryText)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    word.isMuted ? Color.red.opacity(0.10) : MiaTheme.elevated,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
        }
        .buttonStyle(.plain)
    }

    private func playheadProgress(for take: Take) -> Double? {
        guard player.isPlaying, player.currentPlayingID == "take-\(take.id.uuidString)", player.duration > 0 else {
            return nil
        }
        return player.currentTime / player.duration
    }

    private func loadWaveformIfNeeded(force: Bool = false) {
        guard let take = selectedTake,
              force || loadedTakeId != take.id,
              let url = appState.sessionURL(forSessionId: take.sessionId) else {
            return
        }
        loadedTakeId = take.id
        let start = take.startTime
        let end = take.endTime
        Task.detached(priority: .userInitiated) {
            let peaks = WaveformGenerator.generatePeaks(from: url, startTime: start, endTime: end, binCount: 160)
            await MainActor.run {
                self.waveformPeaks = peaks
            }
        }
    }

    private func mutateLine(_ transform: (inout ScriptLine) -> Void) {
        appState.updateActiveProject { project in
            guard let ci = project.chapters.firstIndex(where: { $0.id == chapterId }),
                  let li = project.chapters[ci].lines.firstIndex(where: { $0.id == line.id }) else { return }
            transform(&project.chapters[ci].lines[li])
        }
    }

    private func mutateTake(_ takeId: UUID, _ transform: (inout Take) -> Void) {
        mutateLine { line in
            if let ti = line.takes.firstIndex(where: { $0.id == takeId }) {
                transform(&line.takes[ti])
            }
        }
    }
}
