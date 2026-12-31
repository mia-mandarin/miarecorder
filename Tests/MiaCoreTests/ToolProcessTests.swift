import XCTest
@testable import MiaCore

final class ToolProcessTests: XCTestCase {
    private func shell(_ script: String) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        return p
    }

    func testManyRunsInParallelAllFinish() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<300 {
                group.addTask {
                    let r = try await ToolProcess.run(self.shell("echo \(i); echo e >&2; exit \(i % 3)"))
                    XCTAssertEqual(String(data: r.stdout, encoding: .utf8), "\(i)\n")
                    XCTAssertEqual(r.status, Int32(i % 3))
                }
            }
            try await group.waitForAll()
        }
    }

    func testLargeOutputOnBothStreamsDoesNotBlock() async throws {
        let r = try await ToolProcess.run(shell("head -c 400000 /dev/zero >&2; head -c 400000 /dev/zero"))
        XCTAssertEqual(r.stdout.count, 400_000)
        XCTAssertEqual(r.stderr.count, 400_000)
    }

    func testMissingToolThrows() async {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/nonexistent/tool")
        do { _ = try await ToolProcess.run(p); XCTFail("should throw") } catch {}
    }
}
