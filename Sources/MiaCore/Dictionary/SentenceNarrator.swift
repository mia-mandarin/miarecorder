import CryptoKit
import Foundation

/// Each voice imitates a short recording of the same name.
public enum NarratorVoice: String, CaseIterable, Sendable {
    case female, male, ryan
}

public enum SentenceNarratorError: Error {
    case voiceMissing
    case failed(String)
}

/// Reads whole sentences aloud with a natural voice that runs offline, one sentence at a time.
public actor SentenceNarrator {
    typealias Synthesize = @Sendable (_ sentence: String, _ voice: NarratorVoice, _ output: URL) async throws -> Void

    private struct Job {
        let sentence: String
        let voice: NarratorVoice
        let file: URL
        var waiting: [CheckedContinuation<URL, Error>] = []
    }

    private let directory: URL
    private let cacheLimit: Int
    private let idleTime: Duration
    private let customSynthesize: Synthesize?
    private var queue: [Job] = []
    private var current: Job?
    private var worker: VoiceWorker?
    private var idleTimer: Task<Void, Never>?

    public init() {
        self.init(directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiaRecorder/SentenceDemos"))
    }

    init(directory: URL, cacheLimit: Int = 300_000_000, idleTime: Duration = .seconds(300), synthesize: Synthesize? = nil) {
        self.directory = directory
        self.cacheLimit = cacheLimit
        self.idleTime = idleTime
        customSynthesize = synthesize
    }

    /// Returns a WAV of the sentence, ahead of anything being prepared. Each sentence is made once per voice.
    public func audio(for sentence: String, voice: NarratorVoice) async throws -> URL {
        let file = file(for: sentence, voice: voice)
        if isMade(file) {
            // Recently heard sentences are the last to be cleared away
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return file
        }
        return try await withCheckedThrowingContinuation { continuation in
            if current?.file == file {
                current?.waiting.append(continuation)
                return
            }
            var job = Job(sentence: sentence, voice: voice, file: file)
            if let i = queue.firstIndex(where: { $0.file == file }) { job = queue.remove(at: i) }
            job.waiting.append(continuation)
            queue.insert(job, at: 0)
            startNext()
        }
    }

    /// Makes these sentences in the background, in order, instead of any others being prepared.
    public func prepare(_ sentences: [(text: String, voice: NarratorVoice)]) {
        queue.removeAll { $0.waiting.isEmpty }
        for (sentence, voice) in sentences {
            let file = file(for: sentence, voice: voice)
            guard !isMade(file), current?.file != file, !queue.contains(where: { $0.file == file }) else { continue }
            queue.append(Job(sentence: sentence, voice: voice, file: file))
        }
        startNext()
    }

    /// Gives back the memory the model takes. It loads again when next needed.
    public func unload() {
        queue.removeAll { $0.waiting.isEmpty }
        idleTimer?.cancel()
        worker?.stop()
        worker = nil
    }

    private func startNext() {
        guard current == nil, !queue.isEmpty else { return }
        idleTimer?.cancel()
        let job = queue.removeFirst()
        current = job
        Task {
            let result: Result<URL, Error>
            do {
                try await make(job)
                result = .success(job.file)
            } catch {
                result = .failure(error)
            }
            let waiting = current?.waiting ?? []
            current = nil
            waiting.forEach { $0.resume(with: result) }
            if case .failure = result, waiting.isEmpty { queue.removeAll { $0.waiting.isEmpty } }
            startNext()
            if current == nil { unloadWhenIdle() }
        }
    }

    private func make(_ job: Job) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let unfinished = directory.appendingPathComponent("\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: unfinished) }
        if let customSynthesize {
            try await customSynthesize(job.sentence, job.voice, unfinished)
        } else {
            try await synthesize(job, to: unfinished)
        }
        try? FileManager.default.removeItem(at: job.file)
        try FileManager.default.moveItem(at: unfinished, to: job.file)
        clearOldest()
    }

    private func synthesize(_ job: Job, to output: URL) async throws {
        guard let runtime = BundledTools.locate()?.voiceRuntimeURL, VoiceModel.current.isInstalled else {
            throw SentenceNarratorError.voiceMissing
        }
        let request = VoiceWorker.Request(
            text: job.sentence,
            reference: runtime.appendingPathComponent("references/\(job.voice.rawValue).wav").path,
            output: output.path
        )
        if let worker {
            // One that has been waiting may have died meanwhile; a new one gets another try
            if (try? await worker.perform(request)) != nil { return }
            drop(worker)
        }
        let fresh = try VoiceWorker(runtime: runtime, model: VoiceModel.current.directory)
        worker = fresh
        do {
            try await fresh.waitUntilReady()
            try await fresh.perform(request)
        } catch {
            drop(fresh)
            throw error
        }
    }

    private func drop(_ failed: VoiceWorker) {
        failed.stop()
        if worker === failed { worker = nil }
    }

    private func unloadWhenIdle() {
        idleTimer?.cancel()
        idleTimer = Task { [idleTime] in
            try? await Task.sleep(for: idleTime)
            guard !Task.isCancelled, current == nil else { return }
            unload()
        }
    }

    private func isMade(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }

    private func file(for sentence: String, voice: NarratorVoice) -> URL {
        let key = "\(VoiceModel.current.directory.lastPathComponent)|\(voice.rawValue)|\(sentence)"
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(name).wav")
    }

    private func clearOldest() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        let known = files.compactMap { file in (try? file.resourceValues(forKeys: keys)).map { (file, $0) } }
        var total = 0
        for (file, values) in known.sorted(by: { ($0.1.contentModificationDate ?? .distantPast) > ($1.1.contentModificationDate ?? .distantPast) }) {
            total += values.fileSize ?? 0
            if total > cacheLimit { try? FileManager.default.removeItem(at: file) }
        }
    }
}
