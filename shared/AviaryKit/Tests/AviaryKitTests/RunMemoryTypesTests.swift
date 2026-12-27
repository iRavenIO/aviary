import XCTest

@testable import AviaryKit

// `runMemory` (protocol 47) on the fake daemon, and the reply's shape.

extension FakeDaemon {
    func runMemory(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let result: Result<RunMemoryReply, AviaryError> =
            runId == "unknown"
            ? .failure(AviaryError(.notFound, message: "The run does not exist."))
            : .success(
                RunMemoryReply(
                    files: [
                        RunMemoryFile(
                            path: ".claude/CLAUDE.md", text: "use pnpm\n", sizeBytes: 9,
                            truncated: false)
                    ], source: RunMemorySource(kind: .earlierRun, runNumber: 4, runCount: 5)))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }
}

final class RunMemoryTypesTests: XCTestCase {
    func testTheReplyRoundTrips() throws {
        let reply = RunMemoryReply(
            files: [RunMemoryFile(path: "a.md", text: "x", sizeBytes: 1, truncated: false)],
            source: RunMemorySource(kind: .thisRun, runNumber: 1, runCount: 1), notes: ["n"])
        let data = try XPCEnvelope.encode(reply)
        XCTAssertEqual(try XPCEnvelope.decode(RunMemoryReply.self, from: data), reply)
    }

    func testTheLimitsAreThoseOfThePlan() {
        XCTAssertEqual(RunMemoryLimits.maxFileBytes, 262_144)
        XCTAssertEqual(RunMemoryLimits.maxTotalBytes, 2_097_152)
    }

    func testTheCallReachesTheDaemon() async throws {
        let daemon = FakeDaemon()
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { daemon }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        defer {
            connection.close()
            listener.invalidate()
        }
        let reply = try await connection.runMemory("run_01ARZ3NDEKTSV4RRFFQ69G5FAV")
        XCTAssertEqual(reply.files.map(\.path), [".claude/CLAUDE.md"])
        XCTAssertEqual(reply.source?.runNumber, 4)
        do {
            _ = try await connection.runMemory("unknown")
            XCTFail("an unknown run must be refused")
        } catch let error as AviaryError {
            XCTAssertEqual(error.code, .notFound)
        }
    }
}
