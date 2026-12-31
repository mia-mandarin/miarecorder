import XCTest
@testable import MiaCore

final class SentenceNarratorTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("narrator_\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private actor Log {
        private(set) var made: [String] = []
        func add(_ sentence: String) { made.append(sentence) }
    }

    private func narrator(_ log: Log, cacheLimit: Int = 1_000_000) -> SentenceNarrator {
        SentenceNarrator(directory: directory, cacheLimit: cacheLimit) { sentence, voice, output in
            try await Task.sleep(for: .milliseconds(40))
            await log.add("\(sentence)-\(voice.rawValue)")
            if sentence == "bad" { throw SentenceNarratorError.failed("bad") }
            try Data(repeating: 1, count: 100).write(to: output)
        }
    }

    func testMakesEachSentenceOncePerVoice() async throws {
        let log = Log()
        let first = narrator(log)
        async let a = first.audio(for: "one", voice: .female)
        async let b = first.audio(for: "one", voice: .female)
        let (urlA, urlB) = try await (a, b)
        XCTAssertEqual(urlA, urlB)
        let other = try await first.audio(for: "one", voice: .ryan)
        XCTAssertNotEqual(urlA, other)
        // Kept for the next launch
        _ = try await narrator(log).audio(for: "one", voice: .female)
        let made = await log.made
        XCTAssertEqual(made, ["one-female", "one-ryan"])
    }

    func testRequestedSentenceGoesAheadOfPreparedOnes() async throws {
        let log = Log()
        let narrator = narrator(log)
        await narrator.prepare([("one", .male), ("two", .male), ("three", .male)])
        _ = try await narrator.audio(for: "three", voice: .male)
        let made = await log.made
        XCTAssertEqual(made, ["one-male", "three-male"])
    }

    func testPreparingReplacesEarlierPlans() async throws {
        let log = Log()
        let narrator = narrator(log)
        await narrator.prepare([("one", .male), ("two", .male), ("three", .male)])
        await narrator.prepare([("four", .male)])
        try await Task.sleep(for: .milliseconds(400))
        let made = await log.made
        XCTAssertEqual(made, ["one-male", "four-male"])
    }

    func testFailureIsReportedAndDoesNotBlockTheNext() async throws {
        let narrator = narrator(Log())
        do {
            _ = try await narrator.audio(for: "bad", voice: .female)
            XCTFail("should have failed")
        } catch {}
        _ = try await narrator.audio(for: "good", voice: .female)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }

    func testOldestAudioIsClearedAway() async throws {
        let narrator = narrator(Log(), cacheLimit: 250)
        let one = try await narrator.audio(for: "one", voice: .female)
        let two = try await narrator.audio(for: "two", voice: .female)
        _ = try await narrator.audio(for: "one", voice: .female)
        let three = try await narrator.audio(for: "three", voice: .female)
        XCTAssertEqual([one, two, three].map { FileManager.default.fileExists(atPath: $0.path) }, [true, false, true])
    }
}
