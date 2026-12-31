import AVFoundation
import XCTest
@testable import MiaCore

final class AudioRecorderTests: XCTestCase {
    func testInputDeviceEnumerationPrefersSystemDefault() throws {
        let recorder = AudioRecorder()
        let devices = recorder.availableDevices
        try XCTSkipIf(devices.isEmpty, "No audio input devices available on this host")
        XCTAssertNotNil(recorder.selectedDeviceUID)
        XCTAssertTrue(devices.contains { $0.uid == recorder.selectedDeviceUID })
    }

    func testRealHardwareRecordingWithoutMonitoringProducesValidWAV() async throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw XCTSkip("Microphone permission not granted for test runner")
        }
        let recorder = AudioRecorder()
        recorder.enableMonitoring = false

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("miarec_hw_test_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        try recorder.startRecording(to: tmpURL)
        try await Task.sleep(nanoseconds: 450_000_000)

        recorder.togglePause()
        try await Task.sleep(nanoseconds: 150_000_000)
        recorder.togglePause()

        recorder.setTemporarilyMuted(true)
        try await Task.sleep(nanoseconds: 150_000_000)
        recorder.setTemporarilyMuted(false)
        try await Task.sleep(nanoseconds: 350_000_000)

        let reportedDuration = recorder.stopRecording()
        XCTAssertGreaterThan(reportedDuration, 0.25, "Expected recorded audio frames from input-only mic")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpURL.path))

        let data = try AudioDSP.readMonoFloatSamples(from: tmpURL)
        XCTAssertEqual(data.sampleRate, 48000.0, accuracy: 1.0)
        XCTAssertGreaterThan(data.duration, 0.25)
    }

    func testRealHardwareRecordingWithMonitoringEnabledDoesNotCrash() async throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw XCTSkip("Microphone permission not granted for test runner")
        }
        let recorder = AudioRecorder()
        recorder.enableMonitoring = true

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("miarec_hw_mon_test_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        // Previously threw AVAudioEngine -10875 on MacBook Air Microphone (in=1, out=0)!
        try recorder.startRecording(to: tmpURL)
        try await Task.sleep(nanoseconds: 350_000_000)

        // Toggle monitoring OFF -> ON live while recording
        recorder.enableMonitoring = false
        try await Task.sleep(nanoseconds: 150_000_000)
        recorder.enableMonitoring = true
        try await Task.sleep(nanoseconds: 300_000_000)

        let reportedDuration = recorder.stopRecording()
        XCTAssertGreaterThan(reportedDuration, 0.20)
        let data = try AudioDSP.readMonoFloatSamples(from: tmpURL)
        XCTAssertEqual(data.sampleRate, 48000.0, accuracy: 1.0)
        XCTAssertGreaterThan(data.duration, 0.20)
    }

    /// Regression: resetting the converter per buffer dropped 704 of every 4800 frames (clicks every ~85 ms).
    func testStreamingConverterIsGaplessAcrossCaptureBuffers() throws {
        for (rate, channels) in [(48000.0, 1), (44100.0, 1), (48000.0, 2), (16000.0, 1)] {
            let input = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: AVAudioChannelCount(channels), interleaved: false))
            let output = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false))
            let converter = try XCTUnwrap(StreamingAudioConverter(from: input, to: output))
            var samples: [Float] = []
            func collect(_ b: AVAudioPCMBuffer?) {
                guard let b else { return }
                samples += UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))
            }

            let chunk = 4800, chunks = 40
            for c in 0..<chunks {
                let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(chunk)))
                b.frameLength = AVAudioFrameCount(chunk)
                for ch in 0..<channels {
                    for n in 0..<chunk {
                        b.floatChannelData![ch][n] = Float(0.5 * sin(2 * .pi * 300 * Double(c * chunk + n) / rate))
                    }
                }
                collect(converter.convert(b))
            }
            collect(converter.finish())

            let expected = Double(chunk * chunks) * 48000 / rate
            XCTAssertEqual(Double(samples.count), expected, accuracy: 64, "lost audio at \(rate) Hz / \(channels) ch")
            let interior = samples[500..<(samples.count - 500)]
            let jump = zip(interior, interior.dropFirst()).map { abs($1 - $0) }.max() ?? 1
            XCTAssertLessThan(jump, 0.025, "discontinuity at \(rate) Hz / \(channels) ch")
        }
    }
}
