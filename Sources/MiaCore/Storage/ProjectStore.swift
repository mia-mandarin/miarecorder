import AVFoundation
import Foundation

public final class ProjectStore {
    public let baseDirectory: URL

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.baseDirectory = appSupport.appendingPathComponent("MiaRecorder/Projects", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.baseDirectory, withIntermediateDirectories: true)
    }

    public func projectDirectory(for projectId: UUID) -> URL {
        baseDirectory.appendingPathComponent(projectId.uuidString, isDirectory: true)
    }

    public func audioDirectory(for projectId: UUID) -> URL {
        projectDirectory(for: projectId).appendingPathComponent("audio", isDirectory: true)
    }

    public func recognitionCache(for projectId: UUID) -> RecognitionCache {
        RecognitionCache(directory: projectDirectory(for: projectId).appendingPathComponent("recognition", isDirectory: true))
    }

    public func sessionAudioURL(for session: RecordingSession, in projectId: UUID) -> URL {
        projectDirectory(for: projectId).appendingPathComponent(session.audioFilename)
    }

    public func newSessionURL(projectId: UUID, sessionId: UUID) -> (url: URL, relativeFilename: String) {
        let dir = audioDirectory(for: projectId)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let filename = "audio/\(sessionId.uuidString).wav"
        return (projectDirectory(for: projectId).appendingPathComponent(filename), filename)
    }

    public func save(_ project: Project) throws {
        var copy = project
        copy.updatedAt = Date()
        let dir = projectDirectory(for: copy.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("project.json")
        let data = try encoder.encode(copy)
        try data.write(to: fileURL, options: [.atomic])
    }

    public func loadAll() -> [Project] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
            return []
        }

        var projects: [Project] = []
        for entry in entries {
            let jsonURL = entry.appendingPathComponent("project.json")
            guard let data = try? Data(contentsOf: jsonURL),
                  var project = try? decoder.decode(Project.self, from: data) else {
                continue
            }
            recoverOrphanedSessions(for: &project)
            projects.append(project)
        }
        return projects.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func delete(projectId: UUID) throws {
        let dir = projectDirectory(for: projectId)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    /// Detects any crash-recovered WAV file in `audio/` that wasn't recorded in `project.sessions` yet.
    private func recoverOrphanedSessions(for project: inout Project) {
        let audioDir = audioDirectory(for: project.id)
        guard let files = try? FileManager.default.contentsOfDirectory(at: audioDir, includingPropertiesForKeys: nil) else {
            return
        }
        let known = Set(project.sessions.map(\.audioFilename))
        var changed = false
        for file in files where file.pathExtension.lowercased() == "wav" {
            let rel = "audio/\(file.lastPathComponent)"
            guard !known.contains(rel) else { continue }
            guard let avFile = try? AVAudioFile(forReading: file), avFile.length > 0 else { continue }
            let dur = Double(avFile.length) / max(1.0, avFile.processingFormat.sampleRate)
            let stem = file.deletingPathExtension().lastPathComponent
            let sid = UUID(uuidString: stem) ?? UUID()
            project.sessions.append(RecordingSession(
                id: sid,
                audioFilename: rel,
                sampleRate: avFile.processingFormat.sampleRate,
                duration: dur
            ))
            changed = true
        }
        if changed {
            try? save(project)
        }
    }
}
