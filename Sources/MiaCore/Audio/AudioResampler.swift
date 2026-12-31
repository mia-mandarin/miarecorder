import AVFoundation
import Foundation

public enum AudioResamplerError: LocalizedError {
    case converterCreationFailed
    case readFailed(String)

    public var errorDescription: String? {
        switch self {
        case .converterCreationFailed: return "无法创建音频重采样转换器"
        case .readFailed(let msg): return "音频读取失败：\(msg)"
        }
    }
}

public enum AudioResampler {
    /// Converts any readable audio file (.m4a, .mp3, .wav, etc.) into canonical 48kHz mono 24-bit PCM WAV.
    public static func convertToCanonical48kMonoWAV(inputURL: URL, outputURL: URL) throws {
        try convertWAV(inputURL: inputURL, outputURL: outputURL, sampleRate: 48000, bitDepth: 24)
    }

    /// Converts any readable audio file into 16kHz mono 16-bit PCM WAV required by whisper.cpp and Silero VAD.
    public static func resampleTo16kMonoWAV(inputURL: URL, outputURL: URL) throws {
        try convertWAV(inputURL: inputURL, outputURL: outputURL, sampleRate: 16000, bitDepth: 16)
    }

    /// Copies a user-supplied recording into the project as canonical WAV and returns its duration in seconds.
    /// Leaves no partial file behind on failure, since orphaned WAVs are re-adopted as sessions at next launch.
    public static func importRecording(from inputURL: URL, to outputURL: URL) throws -> Double {
        do {
            try convertToCanonical48kMonoWAV(inputURL: inputURL, outputURL: outputURL)
            let file = try AVAudioFile(forReading: outputURL)
            guard file.length > 0 else {
                throw AudioResamplerError.readFailed("文件中没有可用的音频内容")
            }
            return Double(file.length) / file.processingFormat.sampleRate
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    private static func convertWAV(inputURL: URL, outputURL: URL, sampleRate: Double, bitDepth: Int) throws {
        let inputFile = try AVAudioFile(forReading: inputURL)
        let inputFormat = inputFile.processingFormat

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AudioResamplerError.converterCreationFailed
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw AudioResamplerError.converterCreationFailed
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        let dir = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let outputFile = try AVAudioFile(
            forWriting: outputURL,
            settings: outputSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        let chunkCapacity: AVAudioFrameCount = 16384
        let ratio = sampleRate / max(1.0, inputFormat.sampleRate)
        let outCapacity = AVAudioFrameCount(Double(chunkCapacity) * ratio) + 1024

        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            throw AudioResamplerError.converterCreationFailed
        }

        var reachedEOF = false
        while !reachedEOF {
            outBuffer.frameLength = 0
            var convError: NSError?
            let inputBlock: AVAudioConverterInputBlock = { inNumPackets, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: max(chunkCapacity, inNumPackets)) else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                do {
                    try inputFile.read(into: inBuffer, frameCount: min(chunkCapacity, inNumPackets))
                    if inBuffer.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inBuffer
                } catch {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }

            let status = converter.convert(to: outBuffer, error: &convError, withInputFrom: inputBlock)
            if let convError {
                throw AudioResamplerError.readFailed(convError.localizedDescription)
            }
            if outBuffer.frameLength > 0 {
                try outputFile.write(from: outBuffer)
            }
            if status == .endOfStream || status == .error {
                break
            }
        }
    }
}
