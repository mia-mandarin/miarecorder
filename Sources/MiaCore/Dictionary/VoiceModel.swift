import CryptoKit
import Foundation

/// The speech model behind the natural voices. Too big to ship inside the app, so it is downloaded once.
public struct VoiceModel: Sendable {
    public struct File: Sendable {
        let name: String
        let size: Int64
        let sha256: String

        init(name: String, size: Int64, sha256: String) {
            self.name = name
            self.size = size
            self.sha256 = sha256
        }
    }

    public enum DownloadError: LocalizedError {
        case notEnoughSpace(needed: Int64)
        case server(Int)
        case damaged

        public var errorDescription: String? {
            switch self {
            case .notEnoughSpace(let needed):
                return "磁盘空间不足，需要约 \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file))。"
            case .server(let status): return "下载服务器返回错误（\(status)），请稍后再试。"
            case .damaged: return "下载的文件不完整，请重新下载。"
            }
        }
    }

    public static let current = VoiceModel(
        directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiaRecorder/VoiceModel/voxcpm2-8bit-d5272589"),
        source: URL(string: "https://huggingface.co/mlx-community/VoxCPM2-8bit/resolve/d52725898a0675703f7f9ddc5a4d1a3cdbb99032")!,
        files: [
            File(name: "config.json", size: 5332, sha256: "005406ee534a26bc1821055f8c38ffa46fa6c3d3362bd04af5673a44689d92b8"),
            File(name: "tokenizer.json", size: 3_676_772, sha256: "f8984687e4a92a3503d521396d454b7d68e9fdaab2a0288eb3536c7c1aa4bc20"),
            File(name: "model.safetensors", size: 3_221_772_935, sha256: "c07c59aca742fe8f53384a3da4d8a3b3fd98ddc77066dd4bd35b51e08c34a72f")
        ]
    )

    public let directory: URL
    let source: URL
    let files: [File]

    public var totalSize: Int64 { files.reduce(0) { $0 + $1.size } }

    public var isInstalled: Bool { files.allSatisfy(isInstalled) }

    private func isInstalled(_ file: File) -> Bool {
        let path = directory.appendingPathComponent(file.name).path
        return (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) == file.size
    }

    /// Fetches what is missing. Stopping keeps the part already fetched, and the next download carries on from there.
    public func download(onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let missing = files.filter { !isInstalled($0) }
        let partial = { (file: File) in directory.appendingPathComponent(file.name + ".part") }
        let fetched = { (file: File) in
            (try? fm.attributesOfItem(atPath: partial(file).path)[.size] as? Int64) ?? 0
        }

        let needed = missing.reduce(0) { $0 + $1.size - fetched($1) }
        let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? .max
        guard free > needed + 500_000_000 else { throw DownloadError.notEnoughSpace(needed: needed + 500_000_000) }

        var done = totalSize - missing.reduce(0) { $0 + $1.size }
        for file in missing {
            let part = partial(file)
            if fetched(file) > file.size { try fm.removeItem(at: part) }
            if fetched(file) < file.size {
                let base = done
                try await PartialDownload.run(source.appendingPathComponent(file.name), to: part, from: fetched(file)) {
                    onProgress(Double(base + $0) / Double(totalSize))
                }
            }
            guard fetched(file) == file.size, try await Self.sha256(of: part) == file.sha256 else {
                try? fm.removeItem(at: part)
                throw DownloadError.damaged
            }
            let target = directory.appendingPathComponent(file.name)
            try? fm.removeItem(at: target)
            try fm.moveItem(at: part, to: target)
            done += file.size
            onProgress(Double(done) / Double(totalSize))
        }
    }

    private static func sha256(of url: URL) async throws -> String {
        try await Task.detached {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            while try autoreleasepool(invoking: {
                guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
                hash.update(data: chunk)
                return true
            }) { try Task.checkCancellation() }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
}

/// Appends a download to a file, starting where the file ends.
private final class PartialDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let file: URL
    private let onBytes: @Sendable (Int64) -> Void
    private var received: Int64
    private var reported: Int64 = 0
    private var handle: FileHandle?
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    private init(file: URL, received: Int64, onBytes: @escaping @Sendable (Int64) -> Void) {
        self.file = file
        self.received = received
        self.onBytes = onBytes
    }

    /// - Parameter onBytes: called with the size of the file so far.
    static func run(_ url: URL, to file: URL, from offset: Int64, onBytes: @escaping @Sendable (Int64) -> Void) async throws {
        let download = PartialDownload(file: file, received: offset, onBytes: onBytes)
        let session = URLSession(configuration: .ephemeral, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 || status == 206 else { throw VoiceModel.DownloadError.server(status) }
            if status == 200 { received = 0 } // the server sends the file from its beginning
            if received == 0 { FileManager.default.createFile(atPath: file.path, contents: nil) }
            handle = try FileHandle(forWritingTo: file)
            try handle?.seekToEnd()
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
            received += Int64(data.count)
            if received - reported > 2_000_000 {
                reported = received
                onBytes(received)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        if let error = failure ?? error { continuation?.resume(throwing: error) } else { continuation?.resume() }
        continuation = nil
    }
}
