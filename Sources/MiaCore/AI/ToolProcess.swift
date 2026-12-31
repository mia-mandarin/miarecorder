import Foundation

enum ToolProcess {
    struct Output {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    /// Runs a configured process and waits for it, collecting both output streams at once so the tool never
    /// blocks on a full pipe. Doesn't use `waitUntilExit`, which can wait forever on any thread but the launching one.
    /// - Parameter onStdout: called with each piece of standard output as it arrives.
    static func run(_ process: Process, onStdout: (@Sendable (Data) -> Void)? = nil) async throws -> Output {
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        async let status: Int32 = withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                // Lets the readers below finish
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                continuation.resume(throwing: error)
            }
        }
        async let stdout = readToEnd(outPipe.fileHandleForReading, onData: onStdout)
        async let stderr = readToEnd(errPipe.fileHandleForReading, onData: nil)
        let output = await (stdout, stderr)
        return Output(status: try await status, stdout: output.0, stderr: output.1)
    }

    /// Reads on a dispatch thread: blocking Swift's few cooperative threads could starve the rest of the app.
    private static func readToEnd(_ handle: FileHandle, onData: (@Sendable (Data) -> Void)?) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var all = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    all.append(chunk)
                    onData?(chunk)
                }
                continuation.resume(returning: all)
            }
        }
    }
}
