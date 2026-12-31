import MiaCore
import SwiftUI

/// Every sentence with its recording status; the focused one lists its takes to play, choose or re-record.
struct RecordLineListView: View {
    @EnvironmentObject private var appState: AppState
    let lines: [ScriptLine]
    @ObservedObject var player: AudioPlayer
    let isRecording: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("已录 \(lines.filter { !$0.takes.isEmpty }.count) / \(lines.count) 句")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MiaTheme.secondaryText)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                            row(line, number: index + 1).id(line.id)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 12)
                }
                .onAppear { proxy.scrollTo(appState.focusedLineId, anchor: .center) }
                .onChange(of: appState.focusedLineId) { _, id in
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
        .background(MiaTheme.surface)
    }

    private func row(_ line: ScriptLine, number: Int) -> some View {
        let isFocused = line.id == appState.focusedLineId
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                appState.jumpToLine(line.id)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(number)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MiaTheme.mutedText)
                        .frame(width: 22, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(line.text)
                            .font(.system(size: 12.5, weight: isFocused ? .medium : .regular))
                            .foregroundStyle(MiaTheme.primaryText)
                            .lineLimit(isFocused ? 4 : 2)
                            .multilineTextAlignment(.leading)
                        status(line)
                            .font(.system(size: 11))
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isFocused {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(line.takes.enumerated()), id: \.element.id) { index, take in
                        takeRow(take, number: index + 1, line: line)
                    }
                    Button {
                        appState.recordAgain(line.id)
                    } label: {
                        Label(line.takes.isEmpty && !isReading(line) ? "录这句" : "重录这句", systemImage: "mic")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MiaTheme.accent)
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.leading, 30)
            }
        }
        .padding(8)
        .background(isFocused ? MiaTheme.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func isReading(_ line: ScriptLine) -> Bool {
        isRecording && appState.currentPass?.lineId == line.id
    }

    @ViewBuilder
    private func status(_ line: ScriptLine) -> some View {
        if isReading(line) {
            Text("● 正在录第 \(line.takes.count + 1) 遍").foregroundStyle(MiaTheme.accent)
        } else if let chosen = line.takes.lastIndex(where: \.isStarred) {
            Text("★ 已选用第 \(chosen + 1) 遍 · 共 \(line.takes.count) 遍").foregroundStyle(MiaTheme.sage)
        } else if line.takes.isEmpty {
            Text("未录").foregroundStyle(MiaTheme.mutedText)
        } else {
            Text("已录 \(line.takes.count) 遍").foregroundStyle(MiaTheme.secondaryText)
        }
    }

    private func takeRow(_ take: Take, number: Int, line: ScriptLine) -> some View {
        let isPlaying = player.isPlaying && player.currentPlayingID == "take-\(take.id.uuidString)"
        let isInUse = line.selectedTake?.id == take.id
        return HStack(spacing: 6) {
            Button {
                appState.togglePlayback(of: take)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                        .font(.system(size: 9))
                        .frame(width: 12)
                    Text("第 \(number) 遍")
                        .font(.system(size: 12, weight: isInUse ? .semibold : .regular))
                    Text(formatShortDuration(take.duration))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MiaTheme.mutedText)
                }
                .foregroundStyle(MiaTheme.primaryText)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            if isInUse && !take.isStarred {
                Text("使用中")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MiaTheme.secondaryText)
            }
            Button {
                appState.toggleChoice(takeId: take.id, lineId: line.id)
            } label: {
                Label(take.isStarred ? "已选用" : "选用", systemImage: take.isStarred ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundStyle(take.isStarred ? MiaTheme.sage : MiaTheme.secondaryText)
            }
            .buttonStyle(.plain)
            .help(take.isStarred ? "取消选用" : "剪辑和导出都用这一遍，AI 不会换掉")
        }
        .padding(.vertical, 3)
    }
}
