import AVFoundation

/// Converts a live stream of capture buffers without losing or repeating samples between them.
///
/// `AVAudioConverter` emits output in its own packet sizes and keeps the remainder (e.g. 704 of a 4800-frame
/// buffer) for the next call. Never call `reset()` mid-stream: it discards that remainder, which is audible
/// as periodic clicks and shortens the recording.
final class StreamingAudioConverter {
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat

    init?(from inputFormat: AVAudioFormat, to outputFormat: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else { return nil }
        self.converter = converter
        self.outputFormat = outputFormat
    }

    /// Returns the output available so far, or nil if none is ready yet or conversion failed.
    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let ratio = outputFormat.sampleRate / max(1.0, buffer.format.sampleRate)
        // Headroom so frames carried over from earlier buffers always fit.
        return run(capacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 4096, input: buffer)
    }

    /// Drains the frames still held by the converter. Call once, after the last buffer.
    func finish() -> AVAudioPCMBuffer? {
        run(capacity: 8192, input: nil)
    }

    private func run(capacity: AVAudioFrameCount, input: AVAudioPCMBuffer?) -> AVAudioPCMBuffer? {
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var pending = input
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if let next = pending {
                pending = nil
                outStatus.pointee = .haveData
                return next
            }
            outStatus.pointee = input == nil ? .endOfStream : .noDataNow
            return nil
        }
        guard status != .error, error == nil, output.frameLength > 0 else { return nil }
        return output
    }
}
