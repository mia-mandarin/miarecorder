import XCTest
@testable import MiaCore

final class RecognitionCacheTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cache_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testStoresExactResultsAndPrunesOnlyUnusedOnes() {
        let words = [WordToken(text: "好", startTime: 0.123456789, endTime: 0.3, confidence: 0.7)]
        let segments = [ASRSegment(startTime: 0.123456789, endTime: 0.3, text: "好", words: words)]
        let value = SessionRecognition(speech: [SpeechSegment(start: 0.1, end: 0.4)], primary: segments, secondary: [])
        let first = RecognitionCache(directory: dir.appendingPathComponent("c"))
        XCTAssertNil(first.load(SessionRecognition.self, key: "a"))
        first.save(value, key: "a")
        first.save(value, key: "b")

        let second = RecognitionCache(directory: dir.appendingPathComponent("c"))
        let loaded = second.load(SessionRecognition.self, key: "a")
        XCTAssertEqual(loaded?.primary[0].words[0].startTime, 0.123456789)
        XCTAssertEqual(loaded?.primary[0].words[0].id, words[0].id)
        second.pruneUnused()
        XCTAssertNotNil(second.load(SessionRecognition.self, key: "a"))
        XCTAssertNil(second.load(SessionRecognition.self, key: "b"))
    }

    func testKeyChangesWithAudioAndSettings() throws {
        let audio = dir.appendingPathComponent("a.wav")
        try Data([1, 2]).write(to: audio)
        let before = RecognitionCache.fingerprint(of: audio)
        try Data([1, 2, 3]).write(to: audio)
        XCTAssertNotEqual(before, RecognitionCache.fingerprint(of: audio))
        XCTAssertNil(RecognitionCache.fingerprint(of: dir.appendingPathComponent("missing.wav")))
        XCTAssertNotEqual(RecognitionCache.key(["a", "bc"], model: nil), RecognitionCache.key(["ab", "c"], model: nil))
    }
}
