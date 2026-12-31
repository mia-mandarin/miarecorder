import Foundation

/// The speech model running in a helper process, kept alive between sentences so it is only loaded once.
/// Requests must not overlap. The process ends when this object goes away, or with the app.
final class VoiceWorker: @unchecked Sendable {
    struct Request: Encodable {
        let text: String
        let reference: String
        let output: String
    }

    private struct Answer: Decodable {
        let ready: Bool?
        let seconds: Double?
        let error: String?
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let queue = DispatchQueue(label: "voice-worker", qos: .userInitiated)
    private var buffer = Data()

    /// - Parameter runtime: directory with the helper and everything it runs on.
    init(runtime: URL, model: URL) throws {
        process.executableURL = runtime.appendingPathComponent("python/bin/python3.12")
        // -B: writing compiled files into the app would break its signature
        process.arguments = ["-B", "-s", runtime.appendingPathComponent("worker.py").path, model.path]
        process.environment = [
            "PYTHONPATH": runtime.appendingPathComponent("packages").path,
            "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Writing to a helper that died must fail, not end the app
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    deinit { stop() }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    func waitUntilReady() async throws {
        guard try await answer(to: nil).ready == true else { throw SentenceNarratorError.failed("not ready") }
    }

    func perform(_ request: Request) async throws {
        if let error = try await answer(to: request).error { throw SentenceNarratorError.failed(error) }
    }

    private func answer(to request: Request?) async throws -> Answer {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    if let request {
                        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(request) + Data("\n".utf8))
                    }
                    // Ending the process closes its output, which ends the read below
                    let timeout = DispatchWorkItem { [process] in process.terminate() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: timeout)
                    defer { timeout.cancel() }
                    return try JSONDecoder().decode(Answer.self, from: readLine())
                })
            }
        }
    }

    private func readLine() throws -> Data {
        while true {
            if let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buffer[..<end])
                buffer = Data(buffer[(end + 1)...])
                return line
            }
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { throw SentenceNarratorError.failed("the voice helper stopped") }
            buffer.append(chunk)
        }
    }
}
