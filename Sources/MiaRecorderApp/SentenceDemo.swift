import AVFoundation
import Combine
import MiaCore
import SwiftUI

/// Plays an example reading of a sentence, falling back to the system voice while the natural one is unavailable.
@MainActor
final class SentenceDemo: NSObject, ObservableObject, AVAudioPlayerDelegate {
    enum Phase { case idle, preparing, playing }

    @Published private(set) var phase = Phase.idle
    /// Share of the voice model fetched so far, while it is downloading.
    @Published private(set) var downloadProgress: Double?
    @Published var offersDownload = false
    /// The voice being heard or prepared.
    @Published private(set) var activeVoice: NarratorVoice?
    /// Which reading of the sentence this is, starting from 1.
    @Published private(set) var round = 1
    @Published var isRepeating = AppSettings.shared.repeatsDemo {
        didSet { AppSettings.shared.repeatsDemo = isRepeating }
    }
    @Published var repeatCount = AppSettings.shared.demoRepeatCount {
        didSet { AppSettings.shared.demoRepeatCount = repeatCount }
    }
    var rounds: Int { isRepeating ? repeatCount : 1 }
    var isActive: Bool { phase != .idle }
    var hasNaturalVoice: Bool { model.isInstalled }
    var downloadSize: String { ByteCountFormatter.string(fromByteCount: model.totalSize, countStyle: .file) }

    private let model = VoiceModel.current
    private let narrator = SentenceNarrator()
    private let systemVoice = PronunciationService()
    private var player: AVAudioPlayer?
    private var task: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    /// Nothing is prepared, and no memory used, for people who don't listen to examples.
    private var isInUse = false
    /// Reads the sentence once more, in whichever way it was read before.
    private var playAgain: (() -> Void)?
    private var systemVoiceObserver: AnyCancellable?

    override init() {
        super.init()
        systemVoiceObserver = systemVoice.$isSpeaking.dropFirst().filter { !$0 }
            .sink { [weak self] _ in self?.finishRound() }
    }

    func play(_ sentence: String, voice: NarratorVoice, onFallback: @escaping () -> Void) {
        stop()
        activeVoice = voice
        guard hasNaturalVoice else {
            playWithSystemVoice(sentence)
            return
        }
        isInUse = true
        phase = .preparing
        task = Task {
            let audio = try? await narrator.audio(for: sentence, voice: voice)
            guard !Task.isCancelled else { return }
            if let audio, let player = try? AVAudioPlayer(contentsOf: audio) {
                self.player = player
                player.delegate = self
                playAgain = { player.play() }
                phase = .playing
                if player.play() { return }
            }
            player = nil
            onFallback()
            playWithSystemVoice(sentence)
        }
    }

    private func playWithSystemVoice(_ sentence: String) {
        playAgain = { [systemVoice] in systemVoice.speak(sentence: sentence) }
        phase = .playing
        systemVoice.speak(sentence: sentence)
    }

    /// Reads again after a short breath, or ends. Changing the repeat setting counts from the next round on.
    private func finishRound() {
        guard phase == .playing else { return }
        guard round < rounds else {
            stop()
            return
        }
        task = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            guard round < rounds else {
                stop()
                return
            }
            round += 1
            playAgain?()
        }
    }

    /// Gets sentences ready ahead of time so they play without a wait.
    func prepare(_ sentences: [(text: String, voice: NarratorVoice)]) {
        guard isInUse, hasNaturalVoice else { return }
        Task { await narrator.prepare(sentences) }
    }

    /// Leaves the memory to other work, such as the AI edit.
    func unload() {
        guard isInUse else { return }
        Task { await narrator.unload() }
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        phase = .idle // first, so the voices going quiet don't count as a finished round
        systemVoice.stop()
        playAgain = nil
        activeVoice = nil
        round = 1
    }

    func download(onFinish: @escaping (Error?) -> Void) {
        guard downloadTask == nil else { return }
        downloadProgress = 0
        downloadTask = Task {
            var failure: Error?
            do {
                try await model.download { progress in
                    Task { @MainActor in
                        if self.downloadTask != nil { self.downloadProgress = progress }
                    }
                }
            } catch {
                failure = error
            }
            let wasStopped = Task.isCancelled
            downloadTask = nil
            downloadProgress = nil
            if !wasStopped { onFinish(failure) }
        }
    }

    func stopDownload() { downloadTask?.cancel() }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == finished else { return }
            finishRound()
        }
    }
}

extension NarratorVoice {
    var label: String {
        switch self {
        case .female: return "女声"
        case .male: return "男声"
        case .ryan: return "Ryan"
        }
    }
}

struct SentenceDemoBar: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var demo: SentenceDemo

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("示范")
                    .font(.system(size: 12))
                    .foregroundStyle(MiaTheme.mutedText)
                ForEach(NarratorVoice.allCases, id: \.self, content: voiceButton)
                repeatControl
            }
            .fixedSize()
            downloadStatus
        }
        .alert("下载自然语音", isPresented: $demo.offersDownload) {
            Button("下载") { appState.downloadNaturalVoice() }
            Button("先用系统语音") { appState.playDemoOfCurrentLine() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("自然的示范声音需要先下载一次语音模型（\(demo.downloadSize)），之后完全离线使用。下载期间可以继续录音。")
        }
    }

    private func voiceButton(_ voice: NarratorVoice) -> some View {
        let isActive = demo.activeVoice == voice
        let isLast = appState.narratorVoice == voice
        return Button {
            appState.toggleDemo(voice: voice)
        } label: {
            HStack(spacing: 6) {
                if isActive, demo.phase == .preparing {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: isActive ? "stop.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 10.5))
                }
                Text(voice.label)
                    .font(.system(size: 12.5, weight: .medium))
                if isActive, demo.phase == .playing, demo.rounds > 1 {
                    Text("\(demo.round)/\(demo.rounds)")
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(isActive ? Color.white : isLast ? MiaTheme.accent : MiaTheme.secondaryText)
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(isActive ? MiaTheme.accent : isLast ? MiaTheme.accentSoft : MiaTheme.elevated, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(isActive ? "停止" : isLast ? "用\(voice.label)朗读整句（快捷键 S）" : "用\(voice.label)朗读整句")
    }

    private var repeatControl: some View {
        HStack(spacing: 2) {
            Button {
                demo.isRepeating.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "repeat").font(.system(size: 10.5))
                    Text("连读").font(.system(size: 12.5, weight: .medium))
                }
                .padding(.leading, 13)
                .padding(.trailing, 4)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(demo.isRepeating ? "关闭连读" : "每次示范连读 \(demo.repeatCount) 遍")

            Menu {
                Picker("连读遍数", selection: Binding(
                    get: { demo.repeatCount },
                    set: { demo.repeatCount = $0; demo.isRepeating = true }
                )) {
                    ForEach(AppSettings.demoRepeatCounts, id: \.self) { Text("\($0) 遍").tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Text("\(demo.repeatCount) 遍").font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .padding(.trailing, 10)
        }
        .foregroundStyle(demo.isRepeating ? MiaTheme.sage : MiaTheme.mutedText)
        .background(demo.isRepeating ? MiaTheme.sage.opacity(0.14) : MiaTheme.elevated, in: Capsule())
    }

    @ViewBuilder private var downloadStatus: some View {
        if let progress = demo.downloadProgress {
            HStack(spacing: 6) {
                Text("自然语音下载中 \(Int(progress * 100))%")
                    .monospacedDigit()
                Button("停止") { demo.stopDownload() }
                    .buttonStyle(.plain)
                    .foregroundStyle(MiaTheme.accent)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(MiaTheme.mutedText)
        }
    }
}
