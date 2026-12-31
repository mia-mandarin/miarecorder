import CryptoKit
import Foundation

/// Speech recognition results kept on disk, so running AI again only recognises audio that is new.
/// Keys cover everything a result depends on; a stale entry is simply never looked up again and gets pruned.
public final class RecognitionCache: @unchecked Sendable {
    /// Raise when recognition settings change in a way that alters results.
    private static let version = "1"

    private let directory: URL
    private let lock = NSLock()
    private var used: Set<String> = []

    public init(directory: URL) {
        self.directory = directory
    }

    public static func key(_ parts: [String], model: URL?) -> String {
        let modelSize = model.flatMap { fingerprint(of: $0, includingDate: false) } ?? "none"
        let text = ([version, modelSize] + parts).map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Identifies an audio file without reading it; recordings are never rewritten once finished.
    public static func fingerprint(of url: URL, includingDate: Bool = true) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int else { return nil }
        let date = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return includingDate ? "\(url.lastPathComponent)|\(size)|\(date)" : "\(url.lastPathComponent)|\(size)"
    }

    public static func contentHash(of url: URL) -> String? {
        (try? Data(contentsOf: url)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
    }

    public func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = try? Data(contentsOf: file(key)),
              let value = try? JSONDecoder().decode(type, from: data) else { return nil }
        markUsed(key)
        return value
    }

    public func save<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file(key), options: .atomic)
        markUsed(key)
    }

    /// Removes entries this instance neither read nor wrote. Call after a complete run.
    public func pruneUnused() {
        let keep = lock.withLock { used }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in files where !keep.contains(url.deletingPathExtension().lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func markUsed(_ key: String) {
        lock.withLock { _ = used.insert(key) }
    }

    private func file(_ key: String) -> URL {
        directory.appendingPathComponent(key + ".json")
    }
}

/// Everything recognised in one recording.
public struct SessionRecognition: Codable, Sendable {
    public var speech: [SpeechSegment]
    public var primary: [ASRSegment]
    public var secondary: [ASRSegment]

    public init(speech: [SpeechSegment], primary: [ASRSegment], secondary: [ASRSegment]) {
        self.speech = speech
        self.primary = primary
        self.secondary = secondary
    }
}
