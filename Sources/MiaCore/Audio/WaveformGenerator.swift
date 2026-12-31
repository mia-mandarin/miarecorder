import Accelerate
import AVFoundation
import Foundation

/// High-resolution peak cache (default 200 bins/sec = 5ms resolution) kept in RAM
/// so zoomed multi-paragraph waveforms render and scrub at 60fps without disk I/O.
public struct SessionPeakCache: Sendable {
    public let peaksPerSecond: Double
    public let peaks: [Float]
    public let duration: Double
    public let sampleRate: Double

    public init(peaksPerSecond: Double, peaks: [Float], duration: Double, sampleRate: Double) {
        self.peaksPerSecond = peaksPerSecond
        self.peaks = peaks
        self.duration = duration
        self.sampleRate = sampleRate
    }

    /// Slices and downsamples `[startTime, endTime]` to `targetBins` purely from memory.
    public func slicePeaks(startTime: Double, endTime: Double, targetBins: Int) -> [Float] {
        guard targetBins > 0 else { return [] }
        guard !peaks.isEmpty, endTime > startTime, peaksPerSecond > 0 else {
            return Array(repeating: 0, count: targetBins)
        }
        let loF = max(0, min(peaks.count - 1, Int((startTime * peaksPerSecond).rounded(.down))))
        let hiF = max(loF + 1, min(peaks.count, Int((endTime * peaksPerSecond).rounded(.up))))
        let span = hiF - loF
        var out = [Float](repeating: 0, count: targetBins)
        for i in 0..<targetBins {
            let s = loF + (i * span) / targetBins
            let e = max(s + 1, min(hiF, loF + ((i + 1) * span) / targetBins))
            var m: Float = 0
            for j in s..<e {
                if peaks[j] > m { m = peaks[j] }
            }
            out[i] = m
        }
        return out
    }

    /// Reads the WAV file once and computes both the 200Hz peak cache and the 10ms `AcousticEnvelope`.
    public static func build(from url: URL, peaksPerSecond: Double = 200.0) -> (cache: SessionPeakCache, envelope: AcousticEnvelope)? {
        guard let data = try? AudioDSP.readMonoFloatSamples(from: url), !data.samples.isEmpty else {
            return nil
        }
        let sr = data.sampleRate
        let binSize = max(1, Int((sr / peaksPerSecond).rounded()))
        let count = max(1, (data.samples.count + binSize - 1) / binSize)
        var peaks = [Float](repeating: 0, count: count)
        data.samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<count {
                let start = i * binSize
                let len = min(binSize, data.samples.count - start)
                var maxVal: Float = 0
                vDSP_maxmgv(base + start, 1, &maxVal, vDSP_Length(len))
                peaks[i] = min(1.0, maxVal)
            }
        }
        var globalMax: Float = 0
        vDSP_maxv(peaks, 1, &globalMax, vDSP_Length(peaks.count))
        if globalMax > 0.05 {
            let scale = min(2.2, 0.92 / globalMax)
            var sc = scale
            vDSP_vsmul(peaks, 1, &sc, &peaks, 1, vDSP_Length(peaks.count))
        }
        let cache = SessionPeakCache(
            peaksPerSecond: peaksPerSecond,
            peaks: peaks,
            duration: data.duration,
            sampleRate: sr
        )
        let env = AcousticEnvelope.compute(samples: data.samples, sampleRate: sr, frameDuration: 0.01)
        return (cache, env)
    }
}

public enum WaveformGenerator {
    /// Generates N peak amplitude bins (0...1) for a slice of an audio file using Accelerate vDSP.
    public static func generatePeaks(from url: URL, startTime: Double, endTime: Double, binCount: Int = 180) -> [Float] {
        guard binCount > 0, endTime > startTime else { return Array(repeating: 0, count: max(0, binCount)) }
        guard let data = try? AudioDSP.readSlice(from: url, startTime: startTime, endTime: endTime),
              !data.samples.isEmpty else {
            return Array(repeating: 0, count: binCount)
        }
        return generatePeaks(from: data.samples, binCount: binCount)
    }

    public static func generatePeaks(from samples: [Float], binCount: Int = 180) -> [Float] {
        guard binCount > 0 else { return [] }
        guard !samples.isEmpty else { return Array(repeating: 0, count: binCount) }

        var peaks = [Float](repeating: 0, count: binCount)
        let total = samples.count
        let binSize = max(1, total / binCount)

        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<binCount {
                let start = min(total - 1, i * binSize)
                let end = (i == binCount - 1) ? total : min(total, start + binSize)
                let len = end - start
                if len <= 0 { continue }
                var maxVal: Float = 0
                vDSP_maxmgv(base + start, 1, &maxVal, vDSP_Length(len))
                peaks[i] = min(1.0, maxVal)
            }
        }

        // Light visual normalization so quiet speech still reads cleanly
        var globalMax: Float = 0
        vDSP_maxv(peaks, 1, &globalMax, vDSP_Length(peaks.count))
        if globalMax > 0.05 {
            let scale = min(2.5, 0.92 / globalMax)
            for i in 0..<peaks.count {
                peaks[i] = min(1.0, peaks[i] * scale)
            }
        }
        return peaks
    }
}
