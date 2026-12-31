import Foundation

public struct BundledTools: Sendable {
    public let whisperCLIURL: URL
    public let vadCLIURL: URL
    public let whisperModelURL: URL
    public let vadModelURL: URL
    public let sherpaOfflineURL: URL?
    public let senseVoiceModelURL: URL?
    public let senseVoiceTokensURL: URL?

    public init(
        whisperCLIURL: URL,
        vadCLIURL: URL,
        whisperModelURL: URL,
        vadModelURL: URL,
        sherpaOfflineURL: URL? = nil,
        senseVoiceModelURL: URL? = nil,
        senseVoiceTokensURL: URL? = nil
    ) {
        self.whisperCLIURL = whisperCLIURL
        self.vadCLIURL = vadCLIURL
        self.whisperModelURL = whisperModelURL
        self.vadModelURL = vadModelURL
        self.sherpaOfflineURL = sherpaOfflineURL
        self.senseVoiceModelURL = senseVoiceModelURL
        self.senseVoiceTokensURL = senseVoiceTokensURL
    }

    /// Decodes many clips with one model load. Optional: without it, sherpa-onnx-offline reloads the model per batch.
    public var senseVoiceWorkerURL: URL? {
        guard let url = sherpaOfflineURL?.deletingLastPathComponent().appendingPathComponent("sense-voice-worker"),
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    /// Helper that reads sentences aloud with the natural voices. Optional: the system voice takes over without it.
    public var voiceRuntimeURL: URL? {
        let url = whisperModelURL.deletingLastPathComponent().appendingPathComponent("voice")
        return FileManager.default.isExecutableFile(atPath: url.appendingPathComponent("python/bin/python3.12").path) ? url : nil
    }

    public var isComplete: Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: whisperCLIURL.path)
            && fm.isExecutableFile(atPath: vadCLIURL.path)
            && fm.fileExists(atPath: whisperModelURL.path)
            && fm.fileExists(atPath: vadModelURL.path)
    }

    public var hasSenseVoice: Bool {
        let fm = FileManager.default
        guard let cli = sherpaOfflineURL,
              let model = senseVoiceModelURL,
              let tokens = senseVoiceTokensURL else { return false }
        return fm.isExecutableFile(atPath: cli.path)
            && fm.fileExists(atPath: model.path)
            && fm.fileExists(atPath: tokens.path)
    }

    public static func locate() -> BundledTools? {
        let fm = FileManager.default

        func resolveOptionalSenseVoice(helpersDir: URL, modelsDir: URL) -> (URL?, URL?, URL?) {
            let cli = helpersDir.appendingPathComponent("sherpa/sherpa-onnx-offline")
            let model = modelsDir.appendingPathComponent("sense-voice/model.int8.onnx")
            let tokens = modelsDir.appendingPathComponent("sense-voice/tokens.txt")
            let ok = fm.isExecutableFile(atPath: cli.path)
                && fm.fileExists(atPath: model.path)
                && fm.fileExists(atPath: tokens.path)
            return ok ? (cli, model, tokens) : (nil, nil, nil)
        }

        // 1. Inside macOS .app bundle
        let bundleURL = Bundle.main.bundleURL
        let bundleHelpers = bundleURL.appendingPathComponent("Contents/Helpers")
        let bundleModels = bundleURL.appendingPathComponent("Contents/Resources/Models")
        let bSV = resolveOptionalSenseVoice(helpersDir: bundleHelpers, modelsDir: bundleModels)
        let bundled = BundledTools(
            whisperCLIURL: bundleHelpers.appendingPathComponent("whisper-cli"),
            vadCLIURL: bundleHelpers.appendingPathComponent("whisper-vad-speech-segments"),
            whisperModelURL: bundleModels.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin"),
            vadModelURL: bundleModels.appendingPathComponent("ggml-silero-v6.2.0.bin"),
            sherpaOfflineURL: bSV.0,
            senseVoiceModelURL: bSV.1,
            senseVoiceTokensURL: bSV.2
        )
        if bundled.isComplete {
            return bundled
        }

        // 2. Development fallback: walk up from current directory / executable URL
        var candidates: [URL] = [
            URL(fileURLWithPath: fm.currentDirectoryPath)
        ]
        if let execURL = Bundle.main.executableURL {
            var dir = execURL.deletingLastPathComponent()
            for _ in 0..<6 {
                candidates.append(dir)
                dir = dir.deletingLastPathComponent()
            }
        }
        // Source-relative repo root fallback (useful for `swift test`)
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AI
            .deletingLastPathComponent() // MiaCore
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // repo root
        candidates.append(sourceRoot)

        for root in candidates {
            let helpers = root.appendingPathComponent("build/helpers")
            let models = root.appendingPathComponent("models")
            let dSV = resolveOptionalSenseVoice(helpersDir: helpers, modelsDir: models)
            let dev = BundledTools(
                whisperCLIURL: helpers.appendingPathComponent("whisper-cli"),
                vadCLIURL: helpers.appendingPathComponent("whisper-vad-speech-segments"),
                whisperModelURL: models.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin"),
                vadModelURL: models.appendingPathComponent("ggml-silero-v6.2.0.bin"),
                sherpaOfflineURL: dSV.0,
                senseVoiceModelURL: dSV.1,
                senseVoiceTokensURL: dSV.2
            )
            if dev.isComplete {
                return dev
            }
        }

        return nil
    }
}
